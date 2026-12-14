// Chamada generica ao Google Gemini com saida JSON estruturada (responseSchema), usada pelos
// Agentes de Inteligencia Local. Mesmo padrao de _shared/reputation.ts: chave no header, retry com
// backoff em 429/5xx, modelo configuravel por GEMINI_MODEL.
import { getRequiredEnv } from "./google.ts";

const MAX_TENTATIVAS = 5;
const ATRASO_BASE_MS = 3000;
// Teto de espera somada entre tentativas, para caber no limite de tempo da Edge Function.
const ESPERA_MAXIMA_TOTAL_MS = 75_000;

// Le o corpo de erro do Gemini: o 429 traz RetryInfo.retryDelay ("32s") e, em QuotaFailure, o
// nome da cota. Cota por dia nao adianta repetir; cota por minuto, sim, esperando o retryDelay.
export function analisarErroGemini(corpo: string) {
  let espera = 0;
  let diaria = false;
  try {
    // deno-lint-ignore no-explicit-any
    const detalhes: any[] = JSON.parse(corpo)?.error?.details || [];
    for (const d of detalhes) {
      const m = /^(\d+(?:\.\d+)?)s$/.exec(String(d?.retryDelay || ""));
      if (m) espera = Math.ceil(Number(m[1]) * 1000);
      for (const v of d?.violations || []) {
        if (/PerDay/i.test(String(v?.quotaId || v?.quotaMetric || ""))) diaria = true;
      }
    }
  } catch { /* corpo nao e JSON */ }
  return { espera, diaria };
}

export function modeloIa() {
  return Deno.env.get("GEMINI_MODEL") || "gemini-3.5-flash";
}

function sleep(ms: number) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export type SchemaIa = Record<string, unknown>;

// `instrucao` vai como systemInstruction; `entrada` e o JSON de dados do agente. Dados vindos de
// clientes (texto de avaliacoes) devem estar dentro de `entrada`, nunca concatenados na instrucao.
export async function gerarJsonIa<T>(opcoes: {
  instrucao: string;
  entrada: unknown;
  schema: SchemaIa;
  temperatura?: number;
  // Momento (Date.now()) ate o qual a resposta precisa chegar; padrao: 110s a partir de agora.
  prazo?: number;
}): Promise<{ dados: T; modelo: string }> {
  const prazo = opcoes.prazo ?? Date.now() + 110_000;
  const modelo = modeloIa();
  const url = `https://generativelanguage.googleapis.com/v1beta/models/${modelo}:generateContent`;
  const corpo = {
    systemInstruction: { parts: [{ text: opcoes.instrucao }] },
    contents: [{
      role: "user",
      parts: [{ text: `Dados (JSON):\n${JSON.stringify(opcoes.entrada)}` }],
    }],
    generationConfig: {
      temperature: opcoes.temperatura ?? 0.3,
      responseMimeType: "application/json",
      responseSchema: opcoes.schema,
      // Saida estruturada nao precisa de raciocinio longo; "low" corta bastante a latencia.
      thinkingConfig: { thinkingLevel: "low" },
    } as Record<string, unknown>,
  };

  let esperaTotal = 0;
  for (let tentativa = 1; ; tentativa++) {
    const restante = prazo - Date.now();
    if (restante < 8000) throw new Error("A IA demorou demais para responder. Tente rodar de novo em alguns minutos.");
    const inicio = Date.now();
    let resposta: Response;
    try {
      resposta = await fetch(url, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-goog-api-key": getRequiredEnv("GEMINI_API_KEY"),
        },
        body: JSON.stringify(corpo),
        signal: AbortSignal.timeout(Math.min(70_000, restante - 3000)),
      });
    } catch (erro) {
      console.error("Gemini sem resposta", modelo, tentativa, Date.now() - inicio, "ms", erro);
      if (tentativa >= MAX_TENTATIVAS) throw new Error("A IA demorou demais para responder. Tente rodar de novo em alguns minutos.");
      continue;
    }
    console.log("Gemini", modelo, "tentativa", tentativa, "HTTP", resposta.status, Date.now() - inicio, "ms");

    if (resposta.ok) {
      const dados = await resposta.json();
      const texto = dados?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text || "").join("");
      if (!texto) throw new Error("Resposta vazia da IA.");
      try {
        return { dados: JSON.parse(texto) as T, modelo };
      } catch {
        if (tentativa >= MAX_TENTATIVAS) throw new Error("A IA devolveu um JSON invalido.");
        continue;
      }
    }

    const detalhe = await resposta.text().catch(() => "");
    // Modelo que nao aceita thinkingLevel: tira a configuracao e tenta de novo na hora.
    const generationConfig = corpo.generationConfig as Record<string, unknown>;
    if (resposta.status === 400 && generationConfig.thinkingConfig && /thinking/i.test(detalhe)) {
      console.warn("Gemini recusou thinkingConfig; repetindo sem ele.", detalhe.slice(0, 300));
      delete generationConfig.thinkingConfig;
      continue;
    }
    const { espera, diaria } = analisarErroGemini(detalhe);
    const reenviavel = (resposta.status === 429 && !diaria) || resposta.status >= 500;
    const atraso = Math.max(espera, ATRASO_BASE_MS * 2 ** (tentativa - 1)) + Math.random() * 1000;
    if (!reenviavel || tentativa >= MAX_TENTATIVAS || esperaTotal + atraso > ESPERA_MAXIMA_TOTAL_MS || Date.now() + atraso > prazo - 15_000) {
      console.error("Falha Gemini", resposta.status, detalhe.slice(0, 800));
      if (resposta.status === 429) {
        throw new Error(diaria
          ? "A cota diária da IA (Gemini) acabou. O agente volta a funcionar quando a cota renovar."
          : "A IA (Gemini) está no limite de requisições por minuto. Tente de novo em 1 minuto.");
      }
      throw new Error(`Falha na IA (HTTP ${resposta.status}).`);
    }
    esperaTotal += atraso;
    await sleep(atraso);
  }
}
