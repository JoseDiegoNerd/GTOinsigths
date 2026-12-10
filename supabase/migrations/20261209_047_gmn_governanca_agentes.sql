-- GTO Insights - Google Meu Negocio: governanca de unidades e Agentes de Inteligencia Local.
--
-- 1. Governanca das unidades (integracao_google_locais):
--    - Transferir bandeira: a loja passa para outra marca junto com avaliacoes, metricas, fotos e
--      comentarios do Hub de Reputacao (todos tem coluna marca usada pelo RLS). A sincronizacao
--      preserva a marca de uma loja ja gravada (ver salvarLocais), entao a transferencia nao e
--      desfeita na proxima sync.
--    - Remover unidade: oculta (soft delete). A loja continua sendo sincronizada para nao voltar
--      sozinha, mas sai dos KPIs, da tabela, do Dashboard e dos agentes. Pode ser restaurada.
--    Ambas via RPC SECURITY DEFINER (atomicas, com checagem explicita de cargo e acesso as marcas).
--
-- 2. gmn_agentes_execucoes: historico das rodadas dos 4 agentes (Auditor de Perfis, Guardiao de
--    Reputacao, Estrategista Local, Analista de Performance). Escrita so pela Edge Function
--    gmn-agentes (service_role); leitura por marca.
--
-- 3. Cron semanal: toda segunda 11:00 UTC (08:00 em Brasilia), uma chamada por marca x agente,
--    para cada invocacao caber no limite de tempo das Edge Functions. O segredo do cron fica no
--    Vault (nome gmn_agentes_cron_secret) e no secret GMN_AGENTES_CRON_SECRET da funcao; os dois
--    sao criados fora desta migration para o valor nunca ir para o git.
--
-- Seguro para rodar mais de uma vez.

begin;

-- ---------------------------------------------------------------------------------------------
-- 1. Colunas de governanca
-- ---------------------------------------------------------------------------------------------
alter table public.integracao_google_locais
  add column if not exists oculta boolean not null default false,
  add column if not exists oculta_em timestamptz,
  add column if not exists oculta_por uuid references auth.users(id) on delete set null,
  add column if not exists oculta_motivo text,
  add column if not exists marca_original public.bandeira_marca,
  add column if not exists marca_transferida_em timestamptz,
  add column if not exists marca_transferida_por uuid references auth.users(id) on delete set null;

comment on column public.integracao_google_locais.oculta is
  'Unidade removida da rede no GTO Insights (soft delete): fora de KPIs, tabela, Dashboard e agentes. Restauravel.';
comment on column public.integracao_google_locais.marca_original is
  'Marca de origem (da conta Google) quando a unidade foi transferida manualmente de bandeira.';

create index if not exists integracao_google_locais_marca_visivel_idx
  on public.integracao_google_locais (marca)
  where oculta = false;

-- ---------------------------------------------------------------------------------------------
-- 1a. Transferir bandeira
-- ---------------------------------------------------------------------------------------------
create or replace function public.gto_gmn_transferir_unidade(p_local_id uuid, p_nova_marca public.bandeira_marca)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_local public.integracao_google_locais%rowtype;
  v_usuario uuid := auth.uid();
begin
  if v_usuario is null then
    raise exception 'Sessão expirada. Entre novamente.' using errcode = '42501';
  end if;
  if not public.gto_eh_admin_ou_gestor() then
    raise exception 'Apenas Admin ou Gestor podem transferir unidades de bandeira.' using errcode = '42501';
  end if;
  if p_nova_marca is null then
    raise exception 'Informe a bandeira de destino.' using errcode = '22023';
  end if;

  select * into v_local from public.integracao_google_locais where id = p_local_id for update;
  if not found then
    raise exception 'Unidade não encontrada.' using errcode = 'P0002';
  end if;
  if not public.gto_tem_acesso_marca(v_local.marca) or not public.gto_tem_acesso_marca(p_nova_marca) then
    raise exception 'Você não tem acesso a uma das bandeiras envolvidas.' using errcode = '42501';
  end if;
  if v_local.marca = p_nova_marca then
    raise exception 'A unidade já pertence a %.', p_nova_marca using errcode = '22023';
  end if;
  if exists (
    select 1 from public.integracao_google_locais
    where marca = p_nova_marca and location_id = v_local.location_id and id <> v_local.id
  ) then
    raise exception 'Esta loja do Google já está cadastrada em %. Remova a duplicada antes de transferir.', p_nova_marca
      using errcode = '23505';
  end if;

  update public.integracao_google_locais
     set marca = p_nova_marca,
         marca_original = coalesce(marca_original, v_local.marca),
         marca_transferida_em = now(),
         marca_transferida_por = v_usuario,
         atualizado_em = now()
   where id = v_local.id;

  update public.integracao_google_avaliacoes set marca = p_nova_marca, atualizado_em = now() where local_id = v_local.id;
  update public.integracao_google_metricas_diarias set marca = p_nova_marca where local_id = v_local.id;
  update public.integracao_google_fotos set marca = p_nova_marca where local_id = v_local.id;
  update public.comments_reputation set marca = p_nova_marca, atualizado_em = now() where local_id = v_local.id;

  -- O resumo diario do Dashboard e refeito na proxima sync; tira so a foto de hoje da marca antiga.
  delete from public.stage_google_business_profile
   where marca = v_local.marca and id_loja_gmb = v_local.location_id and data_referencia = current_date;

  insert into public.logs_integracao_google (integracao_id, marca, tipo_evento, status, mensagem, payload_resumo)
  values (v_local.integracao_id, p_nova_marca, 'transferencia_marca', 'sucesso',
          format('Unidade "%s" transferida de %s para %s.', coalesce(v_local.nome_loja, v_local.location_id), v_local.marca, p_nova_marca),
          jsonb_build_object('local_id', v_local.id, 'location_id', v_local.location_id, 'de', v_local.marca, 'para', p_nova_marca, 'usuario_id', v_usuario));

  return jsonb_build_object('ok', true, 'local_id', v_local.id, 'de', v_local.marca, 'para', p_nova_marca);
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 1b. Remover (ocultar) / restaurar unidade
-- ---------------------------------------------------------------------------------------------
create or replace function public.gto_gmn_ocultar_unidade(p_local_id uuid, p_ocultar boolean, p_motivo text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_local public.integracao_google_locais%rowtype;
  v_usuario uuid := auth.uid();
begin
  if v_usuario is null then
    raise exception 'Sessão expirada. Entre novamente.' using errcode = '42501';
  end if;
  if not public.gto_eh_admin_ou_gestor() then
    raise exception 'Apenas Admin ou Gestor podem remover ou restaurar unidades.' using errcode = '42501';
  end if;

  select * into v_local from public.integracao_google_locais where id = p_local_id for update;
  if not found then
    raise exception 'Unidade não encontrada.' using errcode = 'P0002';
  end if;
  if not public.gto_tem_acesso_marca(v_local.marca) then
    raise exception 'Você não tem acesso à bandeira desta unidade.' using errcode = '42501';
  end if;

  update public.integracao_google_locais
     set oculta = coalesce(p_ocultar, true),
         oculta_em = case when coalesce(p_ocultar, true) then now() else null end,
         oculta_por = case when coalesce(p_ocultar, true) then v_usuario else null end,
         oculta_motivo = case when coalesce(p_ocultar, true) then nullif(left(trim(p_motivo), 200), '') else null end,
         atualizado_em = now()
   where id = v_local.id;

  if coalesce(p_ocultar, true) then
    delete from public.stage_google_business_profile
     where marca = v_local.marca and id_loja_gmb = v_local.location_id and data_referencia = current_date;
  end if;

  insert into public.logs_integracao_google (integracao_id, marca, tipo_evento, status, mensagem, payload_resumo)
  values (v_local.integracao_id, v_local.marca,
          case when coalesce(p_ocultar, true) then 'unidade_removida' else 'unidade_restaurada' end, 'sucesso',
          format('Unidade "%s" %s.', coalesce(v_local.nome_loja, v_local.location_id),
                 case when coalesce(p_ocultar, true) then 'removida da rede' else 'restaurada' end),
          jsonb_build_object('local_id', v_local.id, 'location_id', v_local.location_id, 'motivo', p_motivo, 'usuario_id', v_usuario));

  return jsonb_build_object('ok', true, 'local_id', v_local.id, 'oculta', coalesce(p_ocultar, true));
end;
$$;

revoke all on function public.gto_gmn_transferir_unidade(uuid, public.bandeira_marca) from public, anon;
revoke all on function public.gto_gmn_ocultar_unidade(uuid, boolean, text) from public, anon;
grant execute on function public.gto_gmn_transferir_unidade(uuid, public.bandeira_marca) to authenticated;
grant execute on function public.gto_gmn_ocultar_unidade(uuid, boolean, text) to authenticated;

-- ---------------------------------------------------------------------------------------------
-- 2. Historico dos agentes
-- ---------------------------------------------------------------------------------------------
create table if not exists public.gmn_agentes_execucoes (
  id uuid primary key default gen_random_uuid(),
  agente text not null check (agente in ('auditor_perfis', 'guardiao_reputacao', 'estrategista_local', 'analista_performance')),
  marca public.bandeira_marca not null,
  origem text not null default 'manual' check (origem in ('agendado', 'manual')),
  status text not null default 'executando' check (status in ('executando', 'concluido', 'erro')),
  resumo text,
  resultado jsonb not null default '{}'::jsonb,
  erro text,
  modelo_ia text,
  solicitado_por uuid references auth.users(id) on delete set null,
  iniciado_em timestamptz not null default now(),
  concluido_em timestamptz
);

comment on table public.gmn_agentes_execucoes is
  'Rodadas dos Agentes de Inteligencia Local (Google Meu Negocio). Escrita apenas pela Edge Function gmn-agentes.';

create index if not exists gmn_agentes_execucoes_marca_agente_idx
  on public.gmn_agentes_execucoes (marca, agente, iniciado_em desc);

alter table public.gmn_agentes_execucoes enable row level security;
alter table public.gmn_agentes_execucoes force row level security;

drop policy if exists "gmn_agentes_execucoes_select_por_marca" on public.gmn_agentes_execucoes;
create policy "gmn_agentes_execucoes_select_por_marca"
on public.gmn_agentes_execucoes
for select
to authenticated
using (public.gto_tem_acesso_marca(marca));

grant select on public.gmn_agentes_execucoes to authenticated;
revoke all on public.gmn_agentes_execucoes from anon;

-- ---------------------------------------------------------------------------------------------
-- 3. Rodada automatica semanal (segunda, 08:00 em Brasilia = 11:00 UTC)
-- ---------------------------------------------------------------------------------------------
select cron.schedule(
  'gmn-agentes-semanal',
  '0 11 * * 1',
  $cron$
  select net.http_post(
    url := 'https://ysreenjwihmwzockyrls.supabase.co/functions/v1/gmn-agentes',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'gmn_agentes_cron_secret')
    ),
    body := jsonb_build_object('agente', agentes.agente, 'marca', marcas.marca, 'origem', 'agendado'),
    timeout_milliseconds := 150000
  )
  from (
    select distinct c.marca
    from public.integracao_google_contas c
    where c.ativo = true and c.conta_confirmada = true and c.ignorada = false
  ) marcas
  cross join (values ('auditor_perfis'), ('guardiao_reputacao'), ('estrategista_local'), ('analista_performance')) as agentes(agente);
  $cron$
);

commit;
