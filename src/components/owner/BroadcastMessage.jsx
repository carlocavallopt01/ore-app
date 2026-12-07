import React, { useState, useEffect, useCallback } from "react";
import { Send, Undo2 } from "lucide-react";
import { sendBroadcastMessage, getBroadcastMessagesAdmin, adminDeleteBroadcastMessage } from "../../lib/api";
import { Button, Card, Textarea, ErrorText, Spinner, EmptyState } from "../ui";

export default function BroadcastMessage() {
  const [message, setMessage] = useState("");
  const [sending, setSending] = useState(false);
  const [error, setError] = useState("");
  const [doneMessage, setDoneMessage] = useState("");
  const [history, setHistory] = useState(null);

  const load = useCallback(async () => {
    try {
      setHistory(await getBroadcastMessagesAdmin());
    } catch (e) {
      setError(e.message || "Errore nel caricamento.");
    }
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  async function submit(e) {
    e.preventDefault();
    if (!message.trim()) return setError("Scrivi un messaggio prima di inviarlo.");
    setSending(true);
    setError("");
    setDoneMessage("");
    try {
      await sendBroadcastMessage(message.trim());
      setMessage("");
      setDoneMessage("Messaggio inviato a tutto lo staff.");
      load();
    } catch (e) {
      setError(e.message || "Errore nell'invio.");
    } finally {
      setSending(false);
    }
  }

  async function remove(id) {
    if (!confirm("Annullare questo messaggio? Chi non l'ha ancora letto in app non lo vedrà più (le email già inviate restano consegnate).")) return;
    try {
      await adminDeleteBroadcastMessage(id);
      load();
    } catch (e) {
      setError(e.message || "Errore nell'eliminazione.");
    }
  }

  return (
    <div className="flex flex-col gap-6">
      <Card className="p-4">
        <form onSubmit={submit} className="flex flex-col gap-3">
          <Textarea
            value={message}
            onChange={(e) => setMessage(e.target.value)}
            placeholder="Scrivi un messaggio per tutto lo staff..."
            rows={5}
          />
          <p className="text-xs text-slate-500 dark:text-slate-400">
            Arriva subito a tutti i dipendenti attivi: via email a chi ha un indirizzo impostato, e in app a tutti al
            prossimo accesso col PIN.
          </p>
          {doneMessage && <p className="text-sm text-emerald-700 dark:text-emerald-400">{doneMessage}</p>}
          <ErrorText>{error}</ErrorText>
          <Button type="submit" disabled={sending} className="self-start">
            {sending ? (
              <Spinner size={16} />
            ) : (
              <>
                <Send size={16} /> Invia a tutto lo staff
              </>
            )}
          </Button>
        </form>
      </Card>

      <div>
        <h2 className="mb-3 text-sm font-700 uppercase tracking-wide text-slate-500 dark:text-slate-400">Messaggi inviati</h2>
        {!history ? (
          <div className="flex justify-center py-8">
            <Spinner className="text-indigo-600" size={24} />
          </div>
        ) : history.length === 0 ? (
          <EmptyState>Nessun messaggio inviato finora.</EmptyState>
        ) : (
          <div className="flex flex-col gap-2">
            {history.map((m) => (
              <Card key={m.id} className="flex items-start justify-between gap-3 p-3">
                <div>
                  <p className="text-xs text-slate-500 dark:text-slate-400">
                    {new Date(m.createdAt).toLocaleString("it-IT")}
                  </p>
                  <p className="whitespace-pre-wrap text-sm text-slate-800 dark:text-slate-100">{m.message}</p>
                </div>
                <button
                  onClick={() => remove(m.id)}
                  title="Annulla questo messaggio"
                  className="flex shrink-0 items-center gap-1 rounded-lg px-2 py-1.5 text-xs font-600 text-red-600 hover:bg-red-50 dark:hover:bg-red-900/30"
                >
                  <Undo2 size={13} /> Annulla
                </button>
              </Card>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
