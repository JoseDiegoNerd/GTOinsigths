// Agentes de Inteligencia Local (Google Meu Negocio): roda UM agente para UMA marca por chamada,
// para caber no limite de tempo das Edge Functions.
//   - Automatico: cron semanal (segunda 08:00 BRT) com header x-cron-secret, uma chamada por
//     marca x agente (migration 20261209_047).
//   - Sob demanda: botao "Rodar agora" na pagina, com JWT do usuario + MFA (aal2) + cargo
//     Admin/Gestor/Coordenador + acesso a marca.
// Cada rodada vira uma linha em gmn_agentes_execucoes (o front le dali via RLS por marca).
import {
  assertAal2,
  assertAcessoMarca,
  assertCargoPermitido,
  getAdminClient,
  getAuthenticatedUser,
  getRequiredEnv,
  jsonResponse,
  safeErrorMessage,
  withCors,
} from "../_shared/google.ts";
import { Agente, AGENTES, executarAgente, rascunharResposta } from "../_shared/gmn-agentes.ts";
import { modeloIa } from "../_shared/ia.ts";

const MARCAS = ["Tesoura de Ouro", "Magazine da Economia", "Free Center Calçados"];
const CARGOS_PERMITIDOS = ["Admin", "Gestor", "Coordenador"];
// Uma rodada "executando" ha mais que isso e considerada travada (timeout da funcao) e nao bloqueia.
const JANELA_EM_ANDAMENTO_MS = 4 * 60 * 1000;
// Limite da Edge Function e 150s: a IA precisa responder ate 125s para sobrar tempo de gravar.
const PRAZO_IA_MS = 125_000;

function comparaSegura(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

Deno.serve(withCors(async (req) => {
  if (req.method !== "POST") return jsonResponse({ error: "Method not allowed" }, 405);

  const supabase = getAdminClient();
  const inicio = Date.now();
  let execucaoId: string | null = null;

  try {
    const body = await req.json().catch(() => ({}));

    // Minuta para uma avaliacao (botao "Responder"): nao cria execucao. Quem pode responder no
    // Google (inclui Analista) pode pedir a minuta, desde que tenha acesso a marca da avaliacao.
    if (body.acao === "rascunho") {
      const user = await getAuthenticatedUser(req);
      await assertAal2(req, user.id);
      await assertCargoPermitido(user.id, [...CARGOS_PERMITIDOS, "Analista"]);
      const { data: avaliacao, error: avaliacaoError } = await supabase
        .from("integracao_google_avaliacoes")
        .select("marca,rating,comentario,local:integracao_google_locais(nome_loja)")
        .eq("review_id", String(body.review_id || ""))
        .limit(1)
        .maybeSingle();
      if (avaliacaoError) throw avaliacaoError;
      if (!avaliacao) return jsonResponse({ error: "Avaliacao nao encontrada." }, 404);
      await assertAcessoMarca(user.id, avaliacao.marca);
      // deno-lint-ignore no-explicit-any
      const loja = (avaliacao as any).local?.nome_loja || "";
      const minuta = await rascunharResposta({ loja, nota: avaliacao.rating, texto: avaliacao.comentario });
      return jsonResponse({ ok: true, ...minuta });
    }

    const agente = String(body.agente || "") as Agente;
    const marca = String(body.marca || "");
    if (!AGENTES.includes(agente)) return jsonResponse({ error: "Agente invalido." }, 400);
    if (!MARCAS.includes(marca)) return jsonResponse({ error: "Selecione uma bandeira." }, 400);

    const cronSecret = req.headers.get("x-cron-secret");
    let origem: "agendado" | "manual" = "manual";
    let usuarioId: string | null = null;

    if (cronSecret) {
      if (!comparaSegura(cronSecret, getRequiredEnv("GMN_AGENTES_CRON_SECRET"))) {
        return jsonResponse({ error: "Segredo de cron invalido." }, 403);
      }
      origem = "agendado";
    } else {
      const user = await getAuthenticatedUser(req);
      await assertAal2(req, user.id);
      await assertCargoPermitido(user.id, CARGOS_PERMITIDOS);
      await assertAcessoMarca(user.id, marca);
      usuarioId = user.id;
    }

    // Rodadas encerradas pela plataforma no limite de tempo ficam "executando" para sempre: marca
    // como erro as que passaram do limite (150s) com folga, para a tela e o cron seguirem em frente.
    await supabase
      .from("gmn_agentes_execucoes")
      .update({ status: "erro", erro: "A rodada passou do tempo limite e foi interrompida.", concluido_em: new Date().toISOString() })
      .eq("status", "executando")
      .lt("iniciado_em", new Date(Date.now() - 4 * 60 * 1000).toISOString());

    const { data: emAndamento, error: andamentoError } = await supabase
      .from("gmn_agentes_execucoes")
      .select("id")
      .eq("agente", agente)
      .eq("marca", marca)
      .eq("status", "executando")
      .gte("iniciado_em", new Date(Date.now() - JANELA_EM_ANDAMENTO_MS).toISOString())
      .limit(1);
    if (andamentoError) throw andamentoError;
    if (emAndamento?.length) {
      return jsonResponse({ error: "Este agente ja esta rodando para esta bandeira. Aguarde terminar." }, 409);
    }

    const { data: execucao, error: insertError } = await supabase
      .from("gmn_agentes_execucoes")
      .insert({ agente, marca, origem, status: "executando", solicitado_por: usuarioId, modelo_ia: modeloIa() })
      .select("id")
      .single();
    if (insertError) throw insertError;
    execucaoId = execucao.id;

    const saida = await executarAgente(agente, marca, inicio + PRAZO_IA_MS);

    const { data: final, error: updateError } = await supabase
      .from("gmn_agentes_execucoes")
      .update({
        status: "concluido",
        resumo: saida.resumo,
        resultado: saida.resultado,
        modelo_ia: saida.modelo,
        concluido_em: new Date().toISOString(),
      })
      .eq("id", execucaoId)
      .select("id,agente,marca,origem,status,resumo,resultado,erro,modelo_ia,iniciado_em,concluido_em")
      .single();
    if (updateError) throw updateError;

    return jsonResponse({ ok: true, execucao: final });
  } catch (error) {
    const mensagem = safeErrorMessage(error, "Nao foi possivel rodar o agente.");
    if (execucaoId) {
      await supabase
        .from("gmn_agentes_execucoes")
        .update({ status: "erro", erro: mensagem, concluido_em: new Date().toISOString() })
        .eq("id", execucaoId);
    }
    return jsonResponse({ error: mensagem }, 400);
  }
}));
