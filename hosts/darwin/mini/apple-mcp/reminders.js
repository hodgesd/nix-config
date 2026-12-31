// Reminders through EventKit, run by server.py as:
//   osascript -l JavaScript reminders.js '<json request>'
// Prints {"ok": ...} or {"error": "..."}.
//
// WHY EventKit and not AppleScript: on the mini one AppleScript lookup takes
// 15-20 s, this takes under half a second, and it needs only the Reminders
// grant (no Automation prompt). WHY JXA: osascript is Apple-signed and always
// there, so nothing is installed. Requests arrive as JSON in argv, so reminder
// text is never spliced into code.
//
// Gotcha: pass $() for a nil object. JXA turns null into NSNull, which crashes
// EventKit.
//
// There is no delete op, on purpose.
ObjC.import('EventKit');

const REMINDER = 1; // EKEntityTypeReminder
const FULL_ACCESS = 3; // EKAuthorizationStatusFullAccess
const UNSET = 1e9; // unset NSDateComponents fields are NSIntegerMax
const js = (x) => ObjC.unwrap(x);
const store = $.EKEventStore.alloc.init;

function check(ok, err) {
  if (!ok) throw new Error(js(err[0].localizedDescription));
}

function openReminders() {
  let found = null;
  store.fetchRemindersMatchingPredicateCompletion(
    store.predicateForIncompleteRemindersWithDueDateStartingEndingCalendars($(), $(), $()),
    (r) => { found = js(r) || []; },
  );
  const end = Date.now() + 15000;
  while (found === null && Date.now() < end) {
    $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.02));
  }
  if (found === null) throw new Error('Reminders did not answer in 15 s');
  return found;
}

function due(r) {
  const c = r.dueDateComponents;
  if (c.isNil()) return '';
  const p = (n) => String(n).padStart(2, '0');
  const day = `${c.year}-${p(c.month)}-${p(c.day)}`;
  return Number(c.hour) > UNSET ? day : `${day} ${p(c.hour)}:${p(c.minute)}`;
}

const show = (r) => ({
  id: js(r.calendarItemIdentifier),
  title: js(r.title) || '',
  list: js(r.calendar.title),
  due: due(r),
  notes: (r.notes.isNil() ? '' : js(r.notes)).slice(0, 200),
});

// Refuses a name two lists share (there are two called Family).
function listNamed(name) {
  const all = js(store.calendarsForEntityType(REMINDER));
  const hits = all.filter((c) => js(c.title) === name);
  if (hits.length !== 1) {
    throw new Error(`${hits.length} lists are named "${name}"; lists: ${all.map((c) => js(c.title)).join(', ')}`);
  }
  return hits[0];
}

// ref is an id from list/create, or text in the title. WHY refuse when several
// match: "complete Call" must never close "Call the bank" when Derrick meant
// "Call mom". An exact title beats partial matches.
function find(ref, open) {
  const text = ref.trim().toLowerCase();
  if (!text) throw new Error('give an id or a title');
  const byId = open.filter((r) => js(r.calendarItemIdentifier).toLowerCase() === text);
  if (byId.length === 1) return byId[0];
  const title = (r) => (js(r.title) || '').toLowerCase();
  let hits = open.filter((r) => title(r) === text);
  if (!hits.length) hits = open.filter((r) => title(r).includes(text));
  if (hits.length === 1) return hits[0];
  if (!hits.length) throw new Error(`no open reminder matches "${ref}"`);
  const some = hits.slice(0, 10).map((r) => `${js(r.calendarItemIdentifier)} | ${js(r.title)} [${js(r.calendar.title)}]`);
  throw new Error(`${hits.length} open reminders match "${ref}"; retry with an id:\n${some.join('\n')}`);
}

// at: [year, month, day, hour, minute], local time.
function setDue(r, at) {
  const c = $.NSDateComponents.alloc.init;
  [c.year, c.month, c.day, c.hour, c.minute] = at;
  c.calendar = $.NSCalendar.currentCalendar;
  r.dueDateComponents = c;
  // The alert is a separate alarm: replace the dated one or it fires at the
  // old time. Location alarms have no absoluteDate and stay.
  for (const a of js(r.alarms) || []) if (!a.absoluteDate.isNil()) r.removeAlarm(a);
  r.addAlarm($.EKAlarm.alarmWithAbsoluteDate(c.date));
}

function save(r) {
  const err = Ref();
  check(store.saveReminderCommitError(r, true, err), err);
}

const OPS = {
  list: () => openReminders().map(show),

  get: (q) => show(find(q.ref, openReminders())),

  create(q) {
    const r = $.EKReminder.reminderWithEventStore(store);
    r.calendar = listNamed(q.list);
    r.title = q.title;
    r.notes = q.notes;
    if (q.priority) r.priority = q.priority;
    if (q.due) setDue(r, q.due);
    if (q.repeat) {
      r.addRecurrenceRule($.EKRecurrenceRule.alloc
        .initRecurrenceWithFrequencyIntervalEnd(q.repeat[0], q.repeat[1], $()));
    }
    save(r);
    return show(r);
  },

  snooze(q) {
    const r = find(q.ref, openReminders());
    const was = due(r) || 'no due date';
    setDue(r, q.due);
    save(r);
    return { ...show(r), was };
  },

  move(q) {
    const r = find(q.ref, openReminders());
    const to = listNamed(q.list);
    const was = js(r.calendar.title);
    r.calendar = to;
    save(r);
    return { ...show(r), was };
  },

  // All or nothing: every lookup runs first, then one commit.
  complete(q) {
    const open = openReminders();
    const hits = q.refs.map((ref) => find(ref, open));
    const done = hits.map(show);
    const err = Ref();
    for (const r of hits) {
      r.completed = true;
      check(store.saveReminderCommitError(r, false, err), err);
    }
    check(store.commit(err), err);
    return done;
  },
};

function run(argv) {
  try {
    if (Number($.EKEventStore.authorizationStatusForEntityType(REMINDER)) !== FULL_ACCESS) {
      throw new Error('no Reminders access; see the TCC runbook in docs/hermes/phase-4.md');
    }
    const q = JSON.parse(argv[0]);
    return JSON.stringify({ ok: OPS[q.op](q) });
  } catch (e) {
    return JSON.stringify({ error: e.message });
  }
}
