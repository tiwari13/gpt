"use client";

import Image from "next/image";
import { useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import {
  ChatMessage,
  Source,
  clearToken,
  deleteKnowledge,
  isLoggedIn,
  listKnowledge,
  listModels,
  streamChat,
  updateCredentials,
  uploadKnowledge,
} from "@/lib/api";

type DisplayMessage = ChatMessage & { sources?: Source[] };

export default function ChatPage() {
  const router = useRouter();
  const [ready, setReady] = useState(false);
  const [messages, setMessages] = useState<DisplayMessage[]>([]);
  const [input, setInput] = useState("");
  const [sending, setSending] = useState(false);
  const [models, setModels] = useState<string[]>([]);
  const [model, setModel] = useState("");
  const [knowledge, setKnowledge] = useState<string[]>([]);
  const [showCreds, setShowCreds] = useState(false);
  const [uploading, setUploading] = useState(false);
  const bottomRef = useRef<HTMLDivElement>(null);
  const fileInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (!isLoggedIn()) {
      router.push("/login");
      return;
    }
    setReady(true);
    listModels().then((d) => {
      setModels(d.models);
      setModel(d.default);
    });
    refreshKnowledge();
  }, [router]);

  useEffect(() => {
    // "auto" (instant), not "smooth" - during streaming this effect fires on
    // every token, and smooth-scroll animations queuing up on top of each
    // other is what caused the visible flicker/jitter while a reply streams.
    bottomRef.current?.scrollIntoView({ behavior: "auto", block: "end" });
  }, [messages]);

  function refreshKnowledge() {
    listKnowledge().then(setKnowledge).catch(() => {});
  }

  async function handleSend() {
    const text = input.trim();
    if (!text || sending) return;
    setInput("");
    const userMsg: DisplayMessage = { role: "user", content: text };
    const assistantMsg: DisplayMessage = { role: "assistant", content: "" };
    const history = [...messages, userMsg];
    setMessages([...history, assistantMsg]);
    setSending(true);

    try {
      await streamChat(
        history,
        model,
        (chunk) => {
          setMessages((prev) => {
            const next = [...prev];
            next[next.length - 1] = {
              ...next[next.length - 1],
              content: next[next.length - 1].content + chunk,
            };
            return next;
          });
        },
        (sources) => {
          setMessages((prev) => {
            const next = [...prev];
            next[next.length - 1] = { ...next[next.length - 1], sources };
            return next;
          });
        },
      );
    } catch {
      setMessages((prev) => {
        const next = [...prev];
        next[next.length - 1] = { ...next[next.length - 1], content: "(error contacting model)" };
        return next;
      });
    } finally {
      setSending(false);
    }
  }

  async function handleUpload(e: React.ChangeEvent<HTMLInputElement>) {
    const file = e.target.files?.[0];
    if (!file) return;
    setUploading(true);
    try {
      await uploadKnowledge(file);
      refreshKnowledge();
    } finally {
      setUploading(false);
      if (fileInputRef.current) fileInputRef.current.value = "";
    }
  }

  function handleLogout() {
    clearToken();
    router.push("/login");
  }

  if (!ready) return null;

  return (
    <div className="flex flex-1">
      {/* Sidebar */}
      <aside className="flex w-72 flex-col border-r border-black/10 bg-white p-4 dark:border-white/10 dark:bg-zinc-900">
        <div className="mb-6 flex items-center gap-2">
          <Image src="/logo.png" alt="FDSGPT" width={32} height={32} className="rounded-full" />
          <span className="font-semibold">FDSGPT</span>
        </div>

        <label className="mb-1 text-xs font-medium uppercase text-zinc-500">Model</label>
        <select
          value={model}
          onChange={(e) => setModel(e.target.value)}
          className="mb-6 rounded-lg border border-black/10 bg-transparent px-2 py-1.5 text-sm dark:border-white/10"
        >
          {models.map((m) => (
            <option key={m} value={m}>
              {m}
            </option>
          ))}
        </select>

        <div className="mb-2 flex items-center justify-between">
          <span className="text-xs font-medium uppercase text-zinc-500">Knowledge</span>
          <button
            onClick={() => fileInputRef.current?.click()}
            disabled={uploading}
            className="flex items-center gap-1.5 text-xs font-medium text-accent-600 hover:underline disabled:no-underline disabled:opacity-60"
          >
            {uploading ? (
              <>
                <Spinner />
                Uploading…
              </>
            ) : (
              "+ Upload"
            )}
          </button>
          <input ref={fileInputRef} type="file" onChange={handleUpload} disabled={uploading} className="hidden" />
        </div>
        <ul className="mb-6 flex-1 space-y-1 overflow-y-auto text-sm">
          {knowledge.length === 0 && <li className="text-zinc-400">No documents yet</li>}
          {knowledge.map((f) => (
            <li key={f} className="flex items-center justify-between gap-2 rounded px-1 py-0.5 hover:bg-black/5 dark:hover:bg-white/5">
              <span className="truncate" title={f}>{f}</span>
              <button
                onClick={async () => {
                  await deleteKnowledge(f);
                  refreshKnowledge();
                }}
                className="text-zinc-400 hover:text-red-500"
              >
                ×
              </button>
            </li>
          ))}
        </ul>

        <button
          onClick={() => setShowCreds(true)}
          className="mb-2 rounded-lg border border-black/10 py-1.5 text-sm hover:bg-black/5 dark:border-white/10 dark:hover:bg-white/5"
        >
          Change credentials
        </button>
        <button
          onClick={handleLogout}
          className="rounded-lg border border-black/10 py-1.5 text-sm hover:bg-black/5 dark:border-white/10 dark:hover:bg-white/5"
        >
          Log out
        </button>
      </aside>

      {/* Chat area */}
      <main className="flex flex-1 flex-col">
        <div className="flex-1 overflow-y-auto px-6 py-6">
          <div className="mx-auto flex max-w-2xl flex-col gap-4">
            {messages.map((m, i) => (
              <div key={i} className={m.role === "user" ? "self-end max-w-[80%]" : "self-start max-w-[80%]"}>
                <div
                  className={
                    m.role === "user"
                      ? "rounded-2xl bg-accent-500 px-4 py-2 text-white"
                      : "rounded-2xl bg-zinc-100 px-4 py-2 dark:bg-zinc-800"
                  }
                >
                  <p className="whitespace-pre-wrap">{m.content || (sending && i === messages.length - 1 ? "…" : "")}</p>
                </div>
                {m.sources && m.sources.length > 0 && (
                  <div className="mt-1 flex flex-wrap gap-1">
                    {/* RAG can retrieve several chunks from the same file - dedupe by filename for display */}
                    {[...new Set(m.sources.map((s) => s.filename))].map((filename) => (
                      <span key={filename} className="rounded-full bg-black/5 px-2 py-0.5 text-xs text-zinc-500 dark:bg-white/10">
                        {filename}
                      </span>
                    ))}
                  </div>
                )}
              </div>
            ))}
            <div ref={bottomRef} />
          </div>
        </div>

        <div className="border-t border-black/10 p-4 dark:border-white/10">
          <div className="mx-auto flex max-w-2xl gap-2">
            <input
              value={input}
              onChange={(e) => setInput(e.target.value)}
              onKeyDown={(e) => e.key === "Enter" && handleSend()}
              placeholder="Ask FDSGPT..."
              className="flex-1 rounded-full border border-black/10 bg-transparent px-4 py-2 outline-none focus:border-accent-500 dark:border-white/10"
            />
            <button
              onClick={handleSend}
              disabled={sending}
              className="rounded-full bg-accent-500 px-5 py-2 font-medium text-white hover:bg-accent-600 disabled:opacity-50"
            >
              Send
            </button>
          </div>
        </div>
      </main>

      {showCreds && <CredentialsModal onClose={() => setShowCreds(false)} />}
    </div>
  );
}

function CredentialsModal({ onClose }: { onClose: () => void }) {
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState("");
  const [saving, setSaving] = useState(false);

  async function handleSave() {
    setSaving(true);
    setError("");
    try {
      await updateCredentials(username, password);
      onClose();
    } catch {
      setError("Failed to update credentials");
    } finally {
      setSaving(false);
    }
  }

  return (
    <div className="fixed inset-0 flex items-center justify-center bg-black/40">
      <div className="w-full max-w-sm rounded-2xl bg-white p-6 dark:bg-zinc-900">
        <h2 className="mb-4 text-lg font-semibold">Change credentials</h2>
        <label className="mb-1 block text-sm font-medium">New username</label>
        <input
          type="text"
          autoCapitalize="none"
          autoCorrect="off"
          value={username}
          onChange={(e) => setUsername(e.target.value)}
          className="mb-3 w-full rounded-lg border border-black/10 bg-transparent px-3 py-2 outline-none dark:border-white/10"
        />
        <label className="mb-1 block text-sm font-medium">New password</label>
        <input
          type="password"
          value={password}
          onChange={(e) => setPassword(e.target.value)}
          className="mb-3 w-full rounded-lg border border-black/10 bg-transparent px-3 py-2 outline-none dark:border-white/10"
        />
        {error && <p className="mb-3 text-sm text-red-500">{error}</p>}
        <div className="flex justify-end gap-2">
          <button onClick={onClose} className="rounded-lg px-4 py-2 text-sm hover:bg-black/5 dark:hover:bg-white/5">
            Cancel
          </button>
          <button
            onClick={handleSave}
            disabled={saving || !username || !password}
            className="rounded-lg bg-accent-500 px-4 py-2 text-sm font-medium text-white hover:bg-accent-600 disabled:opacity-50"
          >
            Save
          </button>
        </div>
      </div>
    </div>
  );
}

function Spinner() {
  return (
    <svg className="h-3.5 w-3.5 animate-spin text-accent-600" viewBox="0 0 24 24" fill="none">
      <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" />
      <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8v4a4 4 0 00-4 4H4z" />
    </svg>
  );
}
