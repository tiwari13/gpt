// The backend runs on the same host as this frontend, just on a different
// port - so resolve it from whatever hostname the browser used to load this
// page, instead of baking one IP in at build time (which broke as soon as
// the server's LAN IP changed). NEXT_PUBLIC_API_URL still works as an
// explicit override for setups where that assumption doesn't hold.
function resolveApiUrl(): string {
  if (process.env.NEXT_PUBLIC_API_URL) return process.env.NEXT_PUBLIC_API_URL;
  const port = process.env.NEXT_PUBLIC_API_PORT || "8010";
  if (typeof window !== "undefined") return `http://${window.location.hostname}:${port}`;
  return `http://localhost:${port}`;
}

const API_URL = resolveApiUrl();

export type ChatMessage = { role: "user" | "assistant" | "system"; content: string };
export type Source = { filename: string; text: string };

function getToken(): string | null {
  if (typeof window === "undefined") return null;
  return localStorage.getItem("fdsgpt_token");
}

export function setToken(token: string) {
  localStorage.setItem("fdsgpt_token", token);
}

export function clearToken() {
  localStorage.removeItem("fdsgpt_token");
}

export function isLoggedIn(): boolean {
  return !!getToken();
}

async function authedFetch(path: string, init: RequestInit = {}): Promise<Response> {
  const token = getToken();
  const headers = new Headers(init.headers);
  if (token) headers.set("Authorization", `Bearer ${token}`);
  const res = await fetch(`${API_URL}${path}`, { ...init, headers });
  if (res.status === 401) {
    clearToken();
    if (typeof window !== "undefined") window.location.href = "/login";
    throw new Error("Session expired");
  }
  return res;
}

export async function login(username: string, password: string): Promise<void> {
  const res = await fetch(`${API_URL}/api/auth/login`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ username, password }),
  });
  if (!res.ok) throw new Error("Invalid username or password");
  const data = await res.json();
  setToken(data.token);
}

export async function updateCredentials(username: string, password: string): Promise<void> {
  const res = await authedFetch("/api/auth/credentials", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ username, password }),
  });
  if (!res.ok) throw new Error("Failed to update credentials");
  const data = await res.json();
  setToken(data.token);
}

export async function listModels(): Promise<{ models: string[]; default: string }> {
  const res = await authedFetch("/api/models");
  return res.json();
}

export async function listKnowledge(): Promise<string[]> {
  const res = await authedFetch("/api/knowledge");
  const data = await res.json();
  return data.files;
}

export async function uploadKnowledge(file: File): Promise<void> {
  const form = new FormData();
  form.append("file", file);
  const res = await authedFetch("/api/knowledge/upload", { method: "POST", body: form });
  if (!res.ok) throw new Error("Upload failed");
}

export async function deleteKnowledge(filename: string): Promise<void> {
  await authedFetch(`/api/knowledge/${encodeURIComponent(filename)}`, { method: "DELETE" });
}

export async function streamChat(
  messages: ChatMessage[],
  model: string,
  onContent: (chunk: string) => void,
  onSources: (sources: Source[]) => void,
): Promise<void> {
  const res = await authedFetch("/api/chat", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ messages, model }),
  });
  if (!res.ok || !res.body) throw new Error("Chat request failed");

  const reader = res.body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";

  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buffer += decoder.decode(value, { stream: true });
    const lines = buffer.split("\n");
    buffer = lines.pop() || "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const event = JSON.parse(line);
      if (event.type === "sources") onSources(event.sources);
      else if (event.type === "content") onContent(event.content);
    }
  }
}
