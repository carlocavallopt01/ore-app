// Tiene in sessionStorage (solo per questa scheda/sessione del browser, mai
// inviato altrove) il codice Titolare o il PIN del dipendente appena
// verificati, così ogni chiamata successiva alle funzioni riservate del
// database può ripresentarli: è il database stesso a controllarli ad ogni
// chiamata, non solo l'interfaccia una volta sola all'ingresso.

const OWNER_CODE_KEY = "ore-owner-code";
const EMPLOYEE_KEY = "ore-employee-session";

export function getOwnerCode() {
  try {
    return sessionStorage.getItem(OWNER_CODE_KEY) || "";
  } catch {
    return "";
  }
}

export function setOwnerCode(code) {
  try {
    if (code) sessionStorage.setItem(OWNER_CODE_KEY, code);
    else sessionStorage.removeItem(OWNER_CODE_KEY);
  } catch {
    // storage non disponibile: l'app continua a funzionare, semplicemente
    // chiederà di nuovo il codice al prossimo giro.
  }
}

// { id, pin } del dipendente che ha appena verificato il PIN, o null.
export function getEmployeeSession() {
  try {
    const raw = sessionStorage.getItem(EMPLOYEE_KEY);
    return raw ? JSON.parse(raw) : null;
  } catch {
    return null;
  }
}

export function setEmployeeSession(session) {
  try {
    if (session) sessionStorage.setItem(EMPLOYEE_KEY, JSON.stringify(session));
    else sessionStorage.removeItem(EMPLOYEE_KEY);
  } catch {
    // come sopra
  }
}
