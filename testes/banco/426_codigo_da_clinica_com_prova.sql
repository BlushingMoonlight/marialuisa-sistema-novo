-- Dados inventados. Teste do sql/426 (DEC-689, trava 162): o cadastro do site num contato que já existia só dá certeza com a prova de que é a
-- mesma pessoa; sem ela, a conversa e o atendimento seguem, e nada passa de um número para o outro. O contato novo segue como sempre.
BEGIN;
CREATE FUNCTION pg_temp.evento(p_tipo text, p_ref text, p_n int, p_mail text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE r jsonb; h text := encode(sha256(convert_to('prova426-' || p_n, 'UTF8')), 'hex'); v_id bigint;
BEGIN
  INSERT INTO ml.api_eventos (marca, evento_id, tipo, conteudo_hash, ref_externa, telefone_hmac, corpo, estado)
  VALUES ('rxsync', gen_random_uuid(), p_tipo, encode(sha256(convert_to(random()::text, 'UTF8')), 'hex'), p_ref, h,
    jsonb_build_object('versao', 1, 'tipo', p_tipo, 'ocorrido_em', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'ref_externa', p_ref,
      'pessoa', jsonb_build_object('nome', 'Pessoa Inventada ' || p_n, 'telefone', '554893442' || (6000 + p_n), 'email', p_mail || '@' || 'ensaio.exemplo'),
      'origem', jsonb_build_object('canal', 'ficha'), 'consentimento', jsonb_build_object('whatsapp', true, 'texto_versao', 'v1'), 'dados', '{}'::jsonb), 'a_trabalhar');
  PERFORM ml.api_trabalhar_eventos();
  SELECT id INTO v_id FROM ml.contatos WHERE marca = 'rxsync' AND numero_hmac = h ORDER BY id DESC LIMIT 1;
  RETURN v_id;
END $f$;
DO $t$
DECLARE a bigint; b bigint; c bigint; d bigint; f bigint; g bigint; i bigint; j bigint; l bigint; n int;
BEGIN
  UPDATE ml.estado_geral SET numero_no_ar = true, parado = false WHERE id;
  UPDATE ml.touch_points SET ligado = true, construido = true WHERE nome IN ('rxsync.tudo', 'rxsync.site', 'rxsync.ficha');

  -- 1. O cadastro normal, de um número novo: a certeza vem com o código, e outro número do mesmo cadastro é a mesma clínica.
  a := pg_temp.evento('ficha.iniciada', 'CLI-T426-1', 1, 'um');
  ASSERT (SELECT ref_clinica = 'CLI-T426-1' AND ref_provada IS NULL AND email_do_comeco FROM ml.contatos WHERE id = a), 'o cadastro novo mudou';
  ASSERT EXISTS (SELECT 1 FROM ml.retomadas WHERE contato_id = a AND estado IN ('esperando', 'ativa')), 'a vez do cadastro novo não abriu';
  b := pg_temp.evento('ficha.concluida', 'CLI-T426-1', 2, 'um');
  ASSERT a <> b AND ml.mesma_clinica(a, b) = 'sim', 'os dois números do mesmo cadastro';

  -- 2. O contato antigo com o e-mail dele: o pedido de demonstração, e depois a conta. Só a conta confirmada com o mesmo e-mail é a prova.
  c := pg_temp.evento('formulario.enviado', 'pedido-426', 3, 'tres');
  ASSERT pg_temp.evento('ficha.iniciada', 'CLI-T426-3', 3, 'tres') = c, 'o cadastro não entrou na conversa que já existia';
  ASSERT (SELECT ref_clinica = 'CLI-T426-3' AND ref_provada = '' FROM ml.contatos WHERE id = c), 'o cadastro não confirmado virou certeza';
  PERFORM pg_temp.evento('ficha.concluida', 'CLI-T426-3', 3, 'tres');
  ASSERT (SELECT ref_clinica = 'CLI-T426-3' AND ref_provada IS NULL FROM ml.contatos WHERE id = c), 'a conta confirmada com o e-mail dele não virou certeza';
  d := pg_temp.evento('ficha.concluida', 'CLI-T426-3', 4, 'tres');
  ASSERT ml.mesma_clinica(c, d) = 'sim' AND ml.mesma_clinica(d, c) = 'sim', 'a mesma clínica, com a prova';

  -- 3. O contato antigo sem e-mail, com um preço combinado: o cadastro com outro e-mail não passa nada ao outro número.
  INSERT INTO ml.contatos (missao_id, tipo, nome, numero, numero_hmac, origem, origem_detalhe, base_legal, estado, ativo, marca, papel_negocio)
  VALUES (ml.missao_permanente('rxsync'), 'pessoa', 'Pessoa Inventada 5', '5548934426005', encode(sha256(convert_to('prova426-5', 'UTF8')), 'hex'), 'site', 'ensaio', 'ensaio', 'respondeu', true, 'rxsync', 2) RETURNING id INTO f;
  ASSERT pg_temp.evento('ficha.iniciada', 'CLI-T426-5', 5, 'cinco') = f, 'o contato antigo';
  PERFORM pg_temp.evento('ficha.concluida', 'CLI-T426-5', 5, 'cinco');
  g := pg_temp.evento('ficha.concluida', 'CLI-T426-5', 6, 'cinco');
  ASSERT (SELECT email IS NOT NULL AND NOT email_do_comeco AND ref_provada = '' FROM ml.contatos WHERE id = f), 'o e-mail que chegou depois serviu de prova';
  ASSERT ml.mesma_clinica(f, g) = 'duvida' AND ml.mesma_clinica(g, f) = 'duvida', 'sem a prova, virou certeza: ' || ml.mesma_clinica(g, f);
  ASSERT ml.numeros_da_clinica(g, 'sim') = '{}' AND ml.numeros_da_clinica(g, 'duvida') = ARRAY[f], 'o preço passaria ao outro número';
  -- O atendimento dele segue: a conversa, a origem do cadastro e o código para perguntar à RXSync.
  ASSERT ml.codigo_na_rxsync(f) = 'CLI-T426-5' AND ml.concluiu_o_cadastro(f), 'o atendimento do próprio número parou';
  -- O Jean informa o e-mail, e a conta confirmada com ele é a prova.
  UPDATE ml.contatos SET email_origem = 'informado pelo Jean' WHERE id = f;
  PERFORM pg_temp.evento('ficha.concluida', 'CLI-T426-5', 5, 'cinco');
  ASSERT ml.mesma_clinica(f, g) = 'sim', 'a prova pelo e-mail do Jean';

  -- 4. Quem já é de uma clínica: um cadastro sem a prova não tira a certeza de antes nem dá a nova; o código de antes, quando volta, vale.
  i := pg_temp.evento('ficha.iniciada', 'CLI-T426-7', 7, 'sete');
  j := pg_temp.evento('ficha.iniciada', 'CLI-T426-7', 8, 'oito');
  PERFORM pg_temp.evento('ficha.concluida', 'CLI-T426-9', 7, 'nove');
  l := pg_temp.evento('ficha.concluida', 'CLI-T426-9', 9, 'nove');
  ASSERT (SELECT ref_clinica = 'CLI-T426-9' AND ref_provada = 'CLI-T426-7' FROM ml.contatos WHERE id = i), 'o código de antes se perdeu';
  ASSERT ml.mesma_clinica(i, j) = 'sim' AND ml.mesma_clinica(j, i) = 'sim', 'a clínica de antes';
  ASSERT ml.mesma_clinica(i, l) = 'duvida' AND ml.mesma_clinica(l, i) = 'duvida' AND ml.mesma_clinica(j, l) = 'nao', 'a clínica do cadastro sem prova';
  PERFORM pg_temp.evento('teste.acabando', 'CLI-T426-9', 7, 'sete');
  ASSERT (SELECT ref_provada = 'CLI-T426-7' FROM ml.contatos WHERE id = i), 'só a conta confirmada é a prova';
  PERFORM pg_temp.evento('ficha.concluida', 'CLI-T426-7', 7, 'outro');
  ASSERT (SELECT ref_clinica = 'CLI-T426-7' AND ref_provada IS NULL FROM ml.contatos WHERE id = i), 'o código de antes não voltou';

  -- 5. A mesma pessoa em dois contatos do mesmo número segue a mesma; o apagado não conta.
  INSERT INTO ml.contatos (missao_id, tipo, nome, numero, numero_hmac, origem, origem_detalhe, base_legal, estado, ativo, marca, papel_negocio)
  SELECT missao_id, tipo, nome, numero, numero_hmac, origem, origem_detalhe, base_legal, estado, false, marca, papel_negocio FROM ml.contatos WHERE id = g RETURNING id INTO n;
  ASSERT ml.mesma_clinica(n, g) = 'sim', 'o mesmo número';
END
$t$;
ROLLBACK;
