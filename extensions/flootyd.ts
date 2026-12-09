const DEFAULT_BASE_URL = "http://127.0.0.1:8081/v1";
const DEFAULT_CONTEXT_WINDOW = 4096;
const DEFAULT_MAX_TOKENS = 2048;
const WAITING_MODEL_ID = "__flootyd_waiting__";

function baseUrl(): string {
    const raw = process.env.FLOOTYD_BASE_URL?.trim() || DEFAULT_BASE_URL;
    return raw.replace(/\/+$/, "");
}

function apiKey(): string {
    return process.env.FLOOTYD_API_KEY?.trim() || "flootyd";
}

function positiveInt(raw: string | undefined, fallback: number): number {
    const value = Number.parseInt(raw ?? "", 10);
    return Number.isFinite(value) && value > 0 ? value : fallback;
}

type FlootydModel = {
    id: string;
    name?: string;
    contextWindow?: number;
    maxTokens?: number;
};

async function fetchModels(signal: AbortSignal): Promise<FlootydModel[]> {
    const response = await fetch(`${baseUrl()}/models`, {
        headers: { Authorization: `Bearer ${apiKey()}` },
        signal,
    });
    if (!response.ok) {
        throw new Error(`FlootyDaemon /v1/models returned HTTP ${response.status}`);
    }
    const body = (await response.json()) as { data?: unknown };
    if (!Array.isArray(body.data)) return [];
    return body.data.flatMap((entry) => {
        if (typeof entry !== "object" || entry === null) return [];
        const id = (entry as { id?: unknown }).id;
        return typeof id === "string" && id.length > 0 ? [{ id }] : [];
    });
}

function toModel(model: FlootydModel, contextWindow: number, maxTokens: number) {
    return {
        id: model.id,
        name: model.name ?? model.id,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        reasoning: false,
        contextWindow: model.contextWindow ?? contextWindow,
        maxTokens: model.maxTokens ?? maxTokens,
    };
}

function catalog(models: FlootydModel[], contextWindow: number, maxTokens: number) {
    if (models.length > 0) return models.map((model) => toModel(model, contextWindow, maxTokens));
    return [{
        id: WAITING_MODEL_ID,
        name: "Flooty (waiting for model)",
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        reasoning: false,
        contextWindow,
        maxTokens,
    }];
}

export default async function flootyd(pi: any): Promise<void> {
    const contextWindow = positiveInt(process.env.FLOOTYD_CONTEXT_WINDOW, DEFAULT_CONTEXT_WINDOW);
    const maxTokens = positiveInt(process.env.FLOOTYD_MAX_TOKENS, DEFAULT_MAX_TOKENS);

    const initial = await fetchModels(AbortSignal.timeout(1500)).catch(() => [] as FlootydModel[]);
    let currentModels = catalog(initial, contextWindow, maxTokens);

    pi.registerProvider("flootyd", {
        name: "FlootyDaemon",
        api: "openai-completions",
        apiKey: apiKey(),
        baseUrl: baseUrl(),
        authHeader: true,
        models: currentModels,
        refreshModels: async (context: { allowNetwork: boolean; signal: AbortSignal }) => {
            if (context.allowNetwork === false) return currentModels;
            try {
                const models = await fetchModels(context.signal);
                currentModels = catalog(models, contextWindow, maxTokens);
            } catch {
                // Keep the last known catalog when the daemon is temporarily unreachable.
            }
            return currentModels;
        },
    });
}