// Chamada generica ao Google Gemini com saida JSON estruturada (responseSchema), usada pelos
// Agentes de Inteligencia Local. Mesmo padrao de _shared/reputation.ts: chave no header, retry com
// backoff em 429/5xx, modelo configuravel por GEMINI_MODEL.
import { getRequiredEnv } from "./google.ts";

const MAX_TENTATIVAS = 4;
const ATRASO_BASE_MS = 2000;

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
}): Promise<{ dados: T; modelo: string }> {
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
    },
  };

  for (let tentativa = 1; ; tentativa++) {
    const resposta = await fetch(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-goog-api-key": getRequiredEnv("GEMINI_API_KEY"),
      },
      body: JSON.stringify(corpo),
    });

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

    const reenviavel = resposta.status === 429 || resposta.status >= 500;
    if (!reenviavel || tentativa >= MAX_TENTATIVAS) {
      const detalhe = await resposta.text().catch(() => "");
      console.error("Falha Gemini", resposta.status, detalhe.slice(0, 500));
      throw new Error(`Falha na IA (HTTP ${resposta.status}).`);
    }
    await sleep(ATRASO_BASE_MS * 2 ** (tentativa - 1) + Math.random() * 500);
  }
}
