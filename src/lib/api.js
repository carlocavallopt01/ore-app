import { supabase } from "./supabaseClient";
import { getOwnerCode, setOwnerCode, getEmployeeSession, setEmployeeSession } from "./session";

function mapEmployee(row) {
  return {
    id: row.id,
    nome: row.nome,
    pin: row.pin,
    hourlyRate: Number(row.hourly_rate) || 0,
    payday: row.payday === null || row.payday === undefined ? null : Number(row.payday),
    email: row.email || "",
    attivo: row.attivo,
    createdAt: row.created_at,
  };
}

function mapShift(row) {
  return {
    id: row.id,
    employeeId: row.employee_id,
    date: row.date,
    startTime: row.start_time,
    endTime: row.end_time,
    locked: row.locked,
    createdAt: row.created_at,
  };
}

// Le righe arrivano "piatte" dalle funzioni admin_get_edit_requests /
// employee_get_unseen_edit_requests (shift_date/shift_start_time/
// shift_end_time), qui ricostruite come oggetto `shift` annidato per il
// resto dell'app.
function mapEditRequest(row) {
  return {
    id: row.id,
    shiftId: row.shift_id,
    employeeId: row.employee_id,
    motivo: row.motivo,
    stato: row.stato,
    createdAt: row.created_at,
    risoltaAt: row.risolta_at,
    risposta: row.risposta,
    vista: row.vista,
    shift: row.shift_id
      ? { date: row.shift_date, startTime: row.shift_start_time, endTime: row.shift_end_time }
      : null,
    proposedDate: row.proposed_date,
    proposedStartTime: row.proposed_start_time,
    proposedEndTime: row.proposed_end_time,
  };
}

function mapAbsenceRequest(row) {
  return {
    id: row.id,
    employeeId: row.employee_id,
    dateFrom: row.date_from,
    dateTo: row.date_to,
    interaGiornata: row.intera_giornata,
    timeFrom: row.time_from,
    timeTo: row.time_to,
    motivo: row.motivo,
    stato: row.stato,
    createdAt: row.created_at,
    risoltaAt: row.risolta_at,
    risposta: row.risposta,
    vista: row.vista,
  };
}

function mapShiftProposal(row) {
  return {
    id: row.id,
    employeeId: row.employee_id,
    date: row.date,
    startTime: row.start_time,
    endTime: row.end_time,
    motivo: row.motivo,
    stato: row.stato,
    createdAt: row.created_at,
    risoltaAt: row.risolta_at,
    risposta: row.risposta,
  };
}

function mapPendingHours(row) {
  return {
    employeeId: row.employee_id,
    nome: row.nome,
    hourlyRate: Number(row.hourly_rate) || 0,
    payday: row.payday === null || row.payday === undefined ? null : Number(row.payday),
    fromDate: row.from_date,
    totalMinutes: Number(row.total_minutes) || 0,
    totalHours: Number(row.total_hours) || 0,
    totalCost: Number(row.total_cost) || 0,
    bonusHours: Number(row.bonus_hours) || 0,
    bonusCost: Number(row.bonus_cost) || 0,
  };
}

function mapBonusCredit(row) {
  return {
    id: row.id,
    employeeId: row.employee_id,
    hours: Number(row.hours) || 0,
    note: row.note || "",
    date: row.date,
    createdAt: row.created_at,
  };
}

function mapMonthlySummary(row) {
  return {
    employeeId: row.employee_id,
    nome: row.nome,
    attivo: row.attivo,
    hourlyRate: Number(row.hourly_rate) || 0,
    totalMinutes: Number(row.total_minutes) || 0,
    totalHours: Number(row.total_hours) || 0,
    totalCost: Number(row.total_cost) || 0,
    shiftCount: Number(row.shift_count) || 0,
  };
}

// Aggiunge automaticamente il codice Titolare già verificato a una chiamata
// RPC riservata al Titolare: ogni funzione del database lo ricontrolla da
// sé, quindi non basta più essere passati dalla schermata del codice.
async function ownerRpc(name, params = {}) {
  const { data, error } = await supabase.rpc(name, { ...params, p_owner_code: getOwnerCode() });
  if (error) throw error;
  return data;
}

// Stesso principio per le funzioni riservate al dipendente che ha appena
// verificato il proprio PIN.
async function employeeRpc(name, params = {}) {
  const session = getEmployeeSession();
  const { data, error } = await supabase.rpc(name, {
    ...params,
    p_employee_id: session?.id,
    p_pin: session?.pin || "",
  });
  if (error) throw error;
  return data;
}

// ---------------------------------------------------------------------
// Dipendenti
// ---------------------------------------------------------------------
export async function getEmployeesPublic() {
  const { data, error } = await supabase.from("employees_public").select("*").order("nome");
  if (error) throw error;
  return data.map((e) => ({ id: e.id, nome: e.nome }));
}

export async function getEmployeesAdmin() {
  const data = await ownerRpc("get_employees_admin");
  return data.map(mapEmployee);
}

// payday: null (non impostato), 0 (fine mese), 1-31 (giorno del mese).
export async function saveEmployee({ id, nome, pin, hourlyRate, attivo, payday, email }) {
  return ownerRpc("admin_save_employee", {
    p_id: id || null,
    p_nome: nome,
    p_pin: pin,
    p_hourly_rate: hourlyRate,
    p_attivo: attivo,
    p_payday: payday === undefined ? null : payday,
    p_email: email || null,
  });
}

export async function verifyEmployeePin(employeeId, pin) {
  const { data, error } = await supabase.rpc("verify_employee_pin", {
    p_employee_id: employeeId,
    p_pin: pin,
  });
  if (error) throw error;
  const ok = Boolean(data);
  // Il PIN resta in memoria per la sessione: serve a ogni chiamata
  // successiva, che lo ricontrolla sempre lato database.
  setEmployeeSession(ok ? { id: employeeId, pin } : null);
  return ok;
}

export function clearEmployeeSession() {
  setEmployeeSession(null);
}

// ---------------------------------------------------------------------
// Codice Titolare
// ---------------------------------------------------------------------
export async function verifyOwnerCode(code) {
  const { data, error } = await supabase.rpc("verify_owner_code", { p_code: code });
  if (error) throw error;
  const ok = Boolean(data);
  setOwnerCode(ok ? code : null);
  return ok;
}

export function clearOwnerSession() {
  setOwnerCode(null);
}

export async function changeOwnerCode(newCode) {
  // set_owner_code usa p_current_code (non p_owner_code come le altre
  // funzioni): non può passare da ownerRpc, che presuppone il nome comune.
  const { error } = await supabase.rpc("set_owner_code", { p_new_code: newCode, p_current_code: getOwnerCode() });
  if (error) throw error;
  // Da qui in poi le chiamate devono ripresentare il nuovo codice.
  setOwnerCode(newCode);
}

// ---------------------------------------------------------------------
// Notifiche email al Titolare (facoltative)
// ---------------------------------------------------------------------
export async function getNotificationEmail() {
  const data = await ownerRpc("get_notification_email");
  return data || "";
}

export async function setNotificationEmail(email) {
  await ownerRpc("set_notification_email", { p_email: email });
}

export async function hasResendApiKey() {
  const data = await ownerRpc("has_resend_api_key");
  return Boolean(data);
}

export async function setResendApiKey(key) {
  await ownerRpc("set_resend_api_key", { p_key: key });
}

// ---------------------------------------------------------------------
// Turni
// ---------------------------------------------------------------------
export async function getShiftsForEmployeeDate(employeeId, date) {
  const session = getEmployeeSession();
  const { data, error } = await supabase.rpc("employee_shifts_for_date", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
    p_date: date,
  });
  if (error) throw error;
  return data.map(mapShift);
}

export async function addShift({ employeeId, date, startTime, endTime }) {
  const session = getEmployeeSession();
  const { error } = await supabase.rpc("employee_add_shift", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
    p_date: date,
    p_start_time: startTime,
    p_end_time: endTime,
  });
  if (error) throw error;
}

export async function getShiftsAdmin({ employeeId, dateFrom, dateTo } = {}) {
  const data = await ownerRpc("admin_get_shifts", {
    p_employee_id: employeeId || null,
    p_date_from: dateFrom || null,
    p_date_to: dateTo || null,
  });
  return data.map(mapShift);
}

export async function adminUpdateShift({ id, date, startTime, endTime }) {
  await ownerRpc("admin_update_shift", {
    p_shift_id: id,
    p_date: date,
    p_start_time: startTime,
    p_end_time: endTime,
  });
}

export async function adminDeleteShift(id) {
  await ownerRpc("admin_delete_shift", { p_shift_id: id });
}

// ---------------------------------------------------------------------
// Richieste di modifica turno
// ---------------------------------------------------------------------
// Correzione di un turno esistente: passare shiftId. Proposta di un turno
// per un giorno passato che non ne ha ancora nessuno: passare invece
// proposedDate/proposedStartTime/proposedEndTime (shiftId omesso).
export async function createEditRequest({ shiftId, employeeId, motivo, proposedDate, proposedStartTime, proposedEndTime }) {
  const session = getEmployeeSession();
  const { error } = await supabase.rpc("employee_create_edit_request", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
    p_shift_id: shiftId || null,
    p_motivo: motivo || null,
    p_proposed_date: proposedDate || null,
    p_proposed_start_time: proposedStartTime || null,
    p_proposed_end_time: proposedEndTime || null,
  });
  if (error) throw error;
}

export async function getEditRequestsAdmin() {
  const data = await ownerRpc("admin_get_edit_requests");
  return data.map(mapEditRequest);
}

export async function resolveEditRequest(id, accetta, risposta) {
  await ownerRpc("resolve_edit_request", {
    p_id: id,
    p_accetta: accetta,
    p_risposta: risposta || null,
  });
}

// ---------------------------------------------------------------------
// Richieste di assenza
// ---------------------------------------------------------------------
export async function createAbsenceRequest({
  employeeId,
  dateFrom,
  dateTo,
  interaGiornata,
  timeFrom,
  timeTo,
  motivo,
}) {
  const session = getEmployeeSession();
  const { error } = await supabase.rpc("employee_create_absence_request", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
    p_date_from: dateFrom,
    p_date_to: dateTo,
    p_intera_giornata: interaGiornata,
    p_time_from: interaGiornata ? null : timeFrom,
    p_time_to: interaGiornata ? null : timeTo,
    p_motivo: motivo || null,
  });
  if (error) throw error;
}

export async function getAbsenceRequestsAdmin() {
  const data = await ownerRpc("admin_get_absence_requests");
  return data.map(mapAbsenceRequest);
}

export async function resolveAbsenceRequest(id, accetta, risposta) {
  await ownerRpc("resolve_absence_request", {
    p_id: id,
    p_accetta: accetta,
    p_risposta: risposta || null,
  });
}

// ---------------------------------------------------------------------
// Turni proposti dal Titolare (es. sostituzione), da accettare/rifiutare
// da parte del dipendente.
// ---------------------------------------------------------------------
export async function createShiftProposal({ employeeId, date, startTime, endTime, motivo }) {
  return ownerRpc("create_shift_proposal", {
    p_employee_id: employeeId,
    p_date: date,
    p_start_time: startTime,
    p_end_time: endTime,
    p_motivo: motivo || null,
  });
}

export async function getShiftProposalsAdmin() {
  const data = await ownerRpc("get_shift_proposals_admin");
  return data.map(mapShiftProposal);
}

export async function getPendingShiftProposals(employeeId) {
  const session = getEmployeeSession();
  const { data, error } = await supabase.rpc("get_pending_shift_proposals", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
  });
  if (error) throw error;
  return data.map(mapShiftProposal);
}

export async function respondShiftProposal(id, accetta, risposta) {
  const session = getEmployeeSession();
  const { error } = await supabase.rpc("respond_shift_proposal", {
    p_id: id,
    p_accetta: accetta,
    p_risposta: risposta || null,
    p_employee_id: session?.id,
    p_pin: session?.pin || "",
  });
  if (error) throw error;
}

// ---------------------------------------------------------------------
// Esito richieste per il dipendente (mostrato al prossimo accesso col PIN)
// ---------------------------------------------------------------------
export async function getUnseenResolvedRequests(employeeId) {
  const session = getEmployeeSession();
  const params = { p_employee_id: employeeId ?? session?.id, p_pin: session?.pin || "" };
  const [edits, absences, broadcasts] = await Promise.all([
    supabase.rpc("employee_get_unseen_edit_requests", params),
    supabase.rpc("employee_get_unseen_absence_requests", params),
    supabase.rpc("employee_get_unseen_broadcasts", params),
  ]);
  if (edits.error) throw edits.error;
  if (absences.error) throw absences.error;
  if (broadcasts.error) throw broadcasts.error;
  return {
    edits: edits.data.map(mapEditRequest),
    absences: absences.data.map(mapAbsenceRequest),
    broadcasts: broadcasts.data.map(mapBroadcastMessage),
  };
}

export async function markEditRequestSeen(id) {
  await employeeRpc("mark_edit_request_seen", { p_id: id });
}

export async function markAbsenceRequestSeen(id) {
  await employeeRpc("mark_absence_request_seen", { p_id: id });
}

export async function markBroadcastSeen(id) {
  await employeeRpc("mark_broadcast_seen", { p_id: id });
}

// ---------------------------------------------------------------------
// Messaggio comune del Titolare a tutto lo staff
// ---------------------------------------------------------------------
function mapBroadcastMessage(row) {
  return { id: row.id, message: row.message, createdAt: row.created_at };
}

export async function sendBroadcastMessage(message) {
  return ownerRpc("send_broadcast_message", { p_message: message });
}

export async function getBroadcastMessagesAdmin() {
  const data = await ownerRpc("admin_get_broadcast_messages");
  return data.map(mapBroadcastMessage);
}

export async function adminDeleteBroadcastMessage(id) {
  await ownerRpc("admin_delete_broadcast_message", { p_id: id });
}

// ---------------------------------------------------------------------
// Pagamenti e riepiloghi
// ---------------------------------------------------------------------
export async function getPendingHours() {
  const data = await ownerRpc("get_pending_hours");
  return data.map(mapPendingHours);
}

// Ore da pagare del singolo dipendente (mai il costo orario), mostrate
// sulla sua home dopo il PIN.
export async function getMyPendingHours(employeeId) {
  const session = getEmployeeSession();
  const { data, error } = await supabase.rpc("get_pending_hours_for_employee", {
    p_employee_id: employeeId ?? session?.id,
    p_pin: session?.pin || "",
  });
  if (error) throw error;
  const row = data[0];
  if (!row) return { fromDate: null, totalMinutes: 0, totalHours: 0, bonusHours: 0 };
  return {
    fromDate: row.from_date,
    totalMinutes: Number(row.total_minutes) || 0,
    totalHours: Number(row.total_hours) || 0,
    bonusHours: Number(row.bonus_hours) || 0,
  };
}

// ---------------------------------------------------------------------
// Bonus accreditati dal Titolare
// ---------------------------------------------------------------------
export async function accreditBonus({ employeeId, hours, note, date }) {
  return ownerRpc("accredit_bonus", {
    p_employee_id: employeeId,
    p_hours: hours,
    p_note: note || null,
    p_date: date || null,
  });
}

export async function getBonusCreditsAdmin({ employeeId, dateFrom } = {}) {
  const data = await ownerRpc("admin_get_bonus_credits", {
    p_employee_id: employeeId || null,
    p_date_from: dateFrom || null,
  });
  return data.map(mapBonusCredit);
}

export async function adminDeleteBonusCredit(id) {
  await ownerRpc("admin_delete_bonus_credit", { p_id: id });
}

export async function markPaid(employeeId, dateTo) {
  await ownerRpc("mark_paid", { p_employee_id: employeeId, p_date_to: dateTo });
}

export async function getPaymentsForEmployee(employeeId) {
  const data = await ownerRpc("admin_get_payments", { p_employee_id: employeeId });
  return data.map((p) => ({ id: p.id, employeeId: p.employee_id, dateTo: p.date_to, paidAt: p.paid_at }));
}

export async function adminDeletePayment(id) {
  await ownerRpc("admin_delete_payment", { p_id: id });
}

export async function adminUpdatePayment(id, dateTo) {
  await ownerRpc("admin_update_payment", { p_id: id, p_date_to: dateTo });
}

export async function getMonthlySummary(year, month) {
  const data = await ownerRpc("get_monthly_summary", { p_year: year, p_month: month });
  return data.map(mapMonthlySummary);
}
