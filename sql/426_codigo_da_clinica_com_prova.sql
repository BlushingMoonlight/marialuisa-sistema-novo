-- 426_codigo_da_clinica_com_prova.sql — O cadastro do site só dá certeza num contato que já existia com a prova de que é a mesma pessoa (DEC-689, travado; trava 162).
-- Quem usa: o 93 (os eventos da RXSync) e quem pergunta pela mesma clínica (o preço combinado, a situação na RXSync, as iniciativas).
-- Pode rodar de novo: sim. Apaga dado: não. Muda dado: não. Nada sai a contato ao rodar e nada liga.
-- O que é:
--   1. ml.contatos.ref_provada: vazia (NULL), o código do contato vale como sempre, também em todos os contatos de hoje. Preenchida, é o código que já tinha prova
--      antes de um cadastro sem ela ('' quando não havia nenhum). ml.contatos.email_do_comeco: o e-mail veio no evento em que o contato nasceu.
--   2. ml.api_trabalhar_eventos: diz, a cada código da RXSync, se há prova. A conversa, o atendimento e os avisos da clínica seguem iguais com ou sem ela.
--   3. ml.contatos_da_clinica: o código sem prova é dúvida, e não certeza.
-- Funções recriadas a partir da última versão: api_trabalhar_eventos (382) e contatos_da_clinica (401).
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

ALTER TABLE ml.contatos ADD COLUMN IF NOT EXISTS ref_provada text;
ALTER TABLE ml.contatos ADD COLUMN IF NOT EXISTS email_do_comeco boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN ml.contatos.ref_provada IS 'RXSync (DEC-689): NULL, o código da clínica no contato vale. Preenchida, o código atual veio de um cadastro sem a prova de ser a mesma pessoa, e este é o que já valia antes (vazio, nenhum). Sai quando a prova chega.';
COMMENT ON COLUMN ml.contatos.email_do_comeco IS 'RXSync (DEC-689): o e-mail veio no evento em que o contato nasceu, e não num evento de depois. A conta confirmada com ele prova que é a mesma pessoa.';
CREATE INDEX IF NOT EXISTS contatos_ref_provada_ix ON ml.contatos (ref_provada) WHERE ref_provada IS NOT NULL;

CREATE OR REPLACE FUNCTION ml.api_trabalhar_eventos()
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ml, pg_catalog, pg_temp
AS $fn$
DECLARE e ml.api_eventos; v_motivo text; v_feitos integer := 0; v_jean integer := 0; v_apagados integer;
  v_avisos jsonb := '[]'; v_origem bigint; v_aviso jsonb; v_tinha boolean; v_provado boolean;
BEGIN
  FOR e IN SELECT * FROM ml.api_eventos WHERE estado = 'a_trabalhar' ORDER BY id LIMIT 50 FOR UPDATE SKIP LOCKED LOOP
    -- Antes de o evento mexer no contato (DEC-689): o número já era de alguém na marca? E o código é mesmo dele? É, se já era o código com
    -- prova, ou se a conta foi confirmada (a ficha.concluida vem depois do código mandado ao e-mail) com o e-mail que o contato já tinha.
    v_tinha := e.marca = 'rxsync' AND e.telefone_hmac IS NOT NULL
      AND EXISTS (SELECT 1 FROM ml.contatos x WHERE x.marca = e.marca AND x.numero_hmac = e.telefone_hmac AND x.esquecido_em IS NULL AND x.apagado_em IS NULL);
    v_provado := NOT v_tinha OR EXISTS (
      SELECT 1 FROM ml.contatos x WHERE x.marca = e.marca AND x.numero_hmac = e.telefone_hmac AND x.esquecido_em IS NULL AND x.apagado_em IS NULL
        AND (COALESCE(x.ref_provada, x.ref_clinica, x.ref_externa) = e.ref_externa
          OR (e.tipo = 'ficha.concluida' AND (x.email_certo OR x.email_do_comeco OR x.email_origem IS NOT NULL) AND lower(x.email) = ml.email_do_evento(e.corpo))));
    -- O aviso da clínica sem telefone, o fim do teste resolvido e o número que voltou a ser da pessoa (DEC-531, trava 163).
    PERFORM ml.anotar_a_clinica(e);
    -- O código da clínica deste evento, para a vez que ele abrir (o gatilho zz_texto_fixo lê daqui).
    PERFORM set_config('ml.ref_da_clinica', CASE WHEN e.marca = 'rxsync' AND e.ref_externa LIKE 'CLI-_%' THEN e.ref_externa ELSE '' END, true);
    IF e.tipo = 'pessoa.esquecer' THEN
      v_motivo := ml.api_esquecer_pessoa(e.marca, e.ref_externa, e.telefone_hmac);
    -- O CRM da RXSync (DEC-581): antes da marca de teste, que não tem CRM.
    ELSIF e.marca = 'rxsync' AND e.tipo IN ('crm.mudou', 'crm.saiu') THEN
      v_motivo := ml.crm_evento(e);
    ELSIF e.marca = 'teste' THEN
      v_motivo := 'registrado';
    -- O chat do site do RXSync entra pelo mesmo caminho da pessoa (DEC-284).
    ELSIF e.tipo IN ('ficha.iniciada', 'ficha.concluida', 'formulario.enviado', 'mini_teste.concluido', 'chat.iniciado') THEN
      v_origem := COALESCE((SELECT max(o.id) FROM ml.origens_do_contato o), 0);
      v_motivo := ml.api_evento_da_pessoa(e);
      -- A conversa do site da AVX que gerou este evento liga ao contato, na mesma transação (DEC-506, trava 147). Um
      -- erro aqui não para a fila: a conversa fica sem vínculo e sai na limpeza de 24 horas.
      IF e.marca = 'avx' AND e.tipo = 'formulario.enviado' THEN
        BEGIN
          PERFORM ml.chat_site_ligar(e, v_origem);
        EXCEPTION WHEN others THEN
          RAISE WARNING 'conversa do site não ligada: %', SQLSTATE;
        END;
      END IF;
    ELSIF ml.caso_de_cliente(e.tipo) OR e.tipo IN ('whatsapp.voltou', 'cliente.pagou') THEN
      v_motivo := ml.api_evento_do_cliente(e);
      IF e.tipo = 'cliente.cancelamento' THEN
        BEGIN
          v_aviso := ml.conta_apagada_no_teste(e);
          -- Pela fila do envio confirmado, na mesma gravação (trava 167): a RXSync conta com este aviso assim que o evento chega.
          IF v_aviso IS NOT NULL AND NOT ml.por_na_fila('conta_apagada', v_aviso->>'detalhe') THEN v_avisos := v_avisos || v_aviso; END IF;
        EXCEPTION WHEN others THEN
          -- Uma falha aqui não desfaz a rodada nem cala o aviso que a RXSync espera: vai com o que o evento traz.
          IF e.jean_avisado THEN
            PERFORM ml.por_na_fila('conta_apagada', jsonb_strip_nulls(jsonb_build_object('marca', 'RXSync', 'nome', NULLIF(ml.frase_limpa(e.corpo->'pessoa'->>'nome', 60), ''),
              'empresa', NULLIF(ml.frase_limpa(e.corpo->'empresa'->>'nome', 80), ''), 'final', right(COALESCE(e.corpo->'pessoa'->>'telefone', ''), 4), 'pergunta', false, 'porque', 'falhou'))::text);
          END IF;
          PERFORM ml.registrar_falha('93 - API - Trabalhar eventos', 'Trabalhar os eventos', 'conta apagada no teste: ' || SQLSTATE);
        END;
      END IF;
    ELSE
      v_motivo := 'sem_trabalho_construido';
    END IF;
    -- O código da clínica fica no contato: quem fez o mini teste antes guarda, na ref_externa, o código do lead (DEC-531).
    IF e.marca = 'rxsync' AND e.ref_externa LIKE 'CLI-_%' AND e.telefone_hmac IS NOT NULL AND e.tipo <> 'pessoa.esquecer' THEN
      -- A conta velha apagada no teste não toma o lugar da mais nova (DEC-609): o código dela só entra em quem não tem nenhum.
      -- No contato que já existia e sem a prova (DEC-689), o código novo entra, mas o que dá certeza continua o de antes (a ref_provada).
      UPDATE ml.contatos SET ref_clinica = e.ref_externa,
        ref_provada = CASE WHEN NOT v_provado THEN COALESCE(ref_provada, ref_clinica, NULLIF(substring(ref_externa FROM '^CLI-.+$'), e.ref_externa), '') END
      WHERE NOT (e.tipo = 'cliente.cancelamento' AND e.corpo->'dados'->'em_teste' IS NOT DISTINCT FROM 'true'::jsonb AND ref_clinica IS NOT NULL)
        AND marca = e.marca AND numero_hmac = e.telefone_hmac
        AND (ref_clinica IS DISTINCT FROM e.ref_externa OR (v_provado AND ref_provada IS NOT NULL)) AND esquecido_em IS NULL AND apagado_em IS NULL;
    END IF;
    -- O e-mail com que o contato nasceu (DEC-689): só ele, e não o que um evento põe depois num contato que já existia.
    IF e.marca = 'rxsync' AND NOT v_tinha AND e.telefone_hmac IS NOT NULL THEN
      UPDATE ml.contatos SET email_do_comeco = true WHERE marca = e.marca AND numero_hmac = e.telefone_hmac AND email IS NOT NULL AND NOT email_do_comeco;
    END IF;
    UPDATE ml.api_eventos SET estado = CASE WHEN v_motivo = 'esquecer_recusado' THEN 'precisa_do_jean' ELSE 'trabalhado' END,
      motivo = v_motivo, trabalhado_em = now(), corpo = NULL,
      -- O esquecer recusado guarda quem é, para o Jean refazer; o resto perde o que identifica a pessoa.
      ref_externa = CASE WHEN v_motivo = 'esquecer_recusado' THEN e.ref_externa END,
      telefone_hmac = CASE WHEN v_motivo = 'esquecer_recusado' THEN e.telefone_hmac END
    WHERE id = e.id;
    IF v_motivo = 'esquecer_recusado' THEN v_jean := v_jean + 1; ELSE v_feitos := v_feitos + 1; END IF;
  END LOOP;
  -- O que a pessoa disse no chat do site sobre ser chamada (DEC-506): a dúvida e a preferência avisam o Jean.
  BEGIN
    v_avisos := v_avisos || ml.chat_site_avisos();
  EXCEPTION WHEN others THEN
    RAISE WARNING 'avisos do chat do site não montados: %', SQLSTATE;
  END;
  PERFORM set_config('ml.ref_da_clinica', '', true);
  DELETE FROM ml.api_eventos WHERE recebido_em < now() - interval '30 days';
  GET DIAGNOSTICS v_apagados = ROW_COUNT;
  RETURN jsonb_build_object('trabalhados', v_feitos, 'precisa_do_jean', v_jean, 'apagados', v_apagados, 'avisos', v_avisos);
END
$fn$;
COMMENT ON FUNCTION ml.api_trabalhar_eventos() IS 'Workflow 93: trabalha os eventos guardados (a pessoa, o cliente, o esquecer, o CRM da RXSync); depois do formulario.enviado da AVX, liga a conversa do site que o gerou ao contato da AVX, na mesma transação (DEC-506, trava 147; DEC-581). O código da clínica num contato que já existia só dá certeza com a prova (DEC-689).';
REVOKE ALL ON FUNCTION ml.api_trabalhar_eventos() FROM PUBLIC;

CREATE OR REPLACE FUNCTION ml.contatos_da_clinica(p_contato bigint)
RETURNS TABLE (contato_id bigint, certeza text)
LANGUAGE plpgsql STABLE
SET search_path = ml, pg_catalog, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE v_ids bigint[] := ARRAY[p_contato]; v_novos bigint[] := v_ids; v_codigos text[];
BEGIN
  -- Só quem tem alguma ligação com o contato (o número, a pessoa, o e-mail, o código ou a empresa), de ligação em ligação.
  WHILE cardinality(v_novos) > 0 LOOP
    -- O código do contato e o que já era dele antes de um cadastro sem prova (DEC-689).
    v_codigos := ARRAY(SELECT u.codigo FROM ml.contatos o CROSS JOIN LATERAL (VALUES (COALESCE(o.ref_clinica, substring(o.ref_externa FROM '^CLI-.+$'))), (NULLIF(o.ref_provada, ''))) u(codigo)
                       WHERE o.id = ANY (v_novos) AND o.marca = 'rxsync' AND u.codigo IS NOT NULL);
    v_novos := ARRAY(
      SELECT DISTINCT n.id FROM ml.contatos n LEFT JOIN ml.pessoas pn ON pn.id = n.pessoa_id
      WHERE n.marca = 'rxsync' AND n.esquecido_em IS NULL AND n.apagado_em IS NULL AND n.id <> ALL (v_ids)
        AND (n.numero_hmac = ANY (ARRAY(SELECT o.numero_hmac FROM ml.contatos o WHERE o.id = ANY (v_novos) AND o.marca = 'rxsync'))
          OR n.pessoa_id = ANY (ARRAY(SELECT o.pessoa_id FROM ml.contatos o WHERE o.id = ANY (v_novos) AND o.marca = 'rxsync'))
          OR n.email = ANY (ARRAY(SELECT o.email FROM ml.contatos o WHERE o.id = ANY (v_novos) AND o.marca = 'rxsync'))
          OR COALESCE(n.ref_clinica, n.ref_externa) = ANY (v_codigos) OR n.ref_provada = ANY (v_codigos)
          OR pn.empresa_id = ANY (ARRAY(SELECT po.empresa_id FROM ml.contatos o JOIN ml.pessoas po ON po.id = o.pessoa_id WHERE o.id = ANY (v_novos) AND o.marca = 'rxsync'))));
    v_ids := v_ids || v_novos;
  END LOOP;
  RETURN QUERY
  WITH c AS MATERIALIZED (
    SELECT x.id, COALESCE('p' || x.pessoa_id, x.numero_hmac) AS dono, x.email, x.pessoa_id,
      -- O e-mail só dá certeza se já valia antes da DEC-661 ou se foi o Jean quem informou; o que se digita no site é dúvida.
      CASE WHEN x.email_certo OR x.email_origem IS NOT NULL THEN x.email END AS email_certo,
      -- Só o código com prova dá certeza; o que veio de um cadastro sem ela (o dito) é dúvida (DEC-689).
      CASE WHEN x.ref_provada IS NULL THEN COALESCE(x.ref_clinica, substring(x.ref_externa FROM '^CLI-.+$')) ELSE NULLIF(x.ref_provada, '') END AS codigo,
      CASE WHEN x.ref_provada IS NOT NULL THEN COALESCE(x.ref_clinica, substring(x.ref_externa FROM '^CLI-.+$')) END AS dito,
      -- A empresa só do CRM da RXSync, ou sem negócio escrito (a da AVX não conta).
      CASE WHEN COALESCE(p.empresa_negocio, 'rxsync') = 'rxsync' THEN p.empresa_id END AS empresa
    FROM ml.contatos x LEFT JOIN ml.pessoas p ON p.id = x.pessoa_id
    WHERE x.id = ANY (v_ids) AND x.marca = 'rxsync' AND x.tipo <> 'grupo' AND x.esquecido_em IS NULL AND x.apagado_em IS NULL),
  -- Os códigos de cada pessoa, por qualquer número dela: com um só, ele vale para o contato que não tem código.
  g AS (
    SELECT d.id, count(DISTINCT d.codigo) AS quantos, min(d.codigo) FILTER (WHERE d.certo) AS um
    FROM (SELECT a.id, u.codigo, u.certo FROM c a JOIN c b ON b.dono = a.dono CROSS JOIN LATERAL (VALUES (b.codigo, true), (b.dito, false)) u(codigo, certo) WHERE u.codigo IS NOT NULL
          UNION ALL SELECT a.id, u.codigo, u.certo FROM c a JOIN c b ON b.email_certo = a.email_certo CROSS JOIN LATERAL (VALUES (b.codigo, true), (b.dito, false)) u(codigo, certo) WHERE u.codigo IS NOT NULL) d GROUP BY d.id),
  y AS (
    SELECT c.*, COALESCE(c.codigo, CASE WHEN g.quantos = 1 THEN g.um END) AS cli, COALESCE(g.quantos, 0) > 1 AS varios
    FROM c LEFT JOIN g ON g.id = c.id)
  SELECT x.id, r.certeza
  FROM y k JOIN y x ON true CROSS JOIN LATERAL (SELECT CASE
    WHEN x.id = k.id OR x.cli = k.cli THEN 'sim'
    -- Dois códigos: a mesma pessoa pode ter dois negócios, ou ter refeito o cadastro; só a empresa em comum é uma rede.
    WHEN x.cli IS NOT NULL AND k.cli IS NOT NULL THEN CASE WHEN x.dono = k.dono OR x.email = k.email OR x.dito IN (k.dito, k.cli) OR k.dito = x.cli THEN 'duvida' END
    WHEN x.dono = k.dono OR x.email_certo = k.email_certo
      -- O Jean disse no CRM que são a mesma empresa: a certeza é dele, e só vale para as duas da mesma palavra (o comando grava as duas
      -- linhas na mesma hora). Duas palavras dele, cada uma sobre outra pessoa, não juntam estas duas.
      OR x.empresa = k.empresa AND EXISTS (SELECT 1 FROM ml.atividades a JOIN ml.atividades b ON b.quando = a.quando
           WHERE a.pessoa_id = x.pessoa_id AND b.pessoa_id = k.pessoa_id
             AND a.quem = 'jean' AND a.tipo = 'jean_contou' AND a.texto LIKE '%é a mesma empresa de outra pessoa do CRM%'
             AND b.quem = 'jean' AND b.tipo = 'jean_contou' AND b.texto LIKE '%é a mesma empresa de outra pessoa do CRM%')
      -- A pessoa com mais de um código: não dá para saber de qual clínica é o contato sem código.
      THEN CASE WHEN x.varios OR k.varios THEN 'duvida' ELSE 'sim' END
    WHEN x.email = k.email OR x.empresa = k.empresa OR x.dito IN (k.dito, k.cli) OR k.dito = x.cli THEN 'duvida' END AS certeza) r
  WHERE k.id = p_contato AND r.certeza IS NOT NULL;
END
$fn$;
COMMENT ON FUNCTION ml.contatos_da_clinica(bigint) IS 'Os contatos da RXSync da mesma clínica deste, com ele junto (DEC-570, trava 162): sim (o mesmo código CLI, com prova; a mesma pessoa ou número sem códigos diferentes; ou a mesma empresa pela palavra do Jean) ou duvida (a mesma pessoa com dois códigos, só o mesmo e-mail, DEC-661, o código de um cadastro sem prova, DEC-689, ou só a empresa achada na busca, que pode ser uma rede). As unidades com códigos diferentes não vêm.';
REVOKE ALL ON FUNCTION ml.contatos_da_clinica(bigint) FROM PUBLIC;
