// A live, simplified version of the app's map, with its three views:
//  - Long-term parking: one line per block, colored by how soon a car parked
//    there now would have to move for street cleaning, with countdown pills
//    when zoomed in.
//  - Day parking: one line per block, colored by whether a car can stay the
//    next two hours free, paid, commercial-only or not at all, counting
//    cleaning, no standing, stopping or parking, truck loading zones and
//    meters, as the app does.
//  - Cleaning days: every block face as a curb stripe split by restricted day,
//    with day pills along the street when zoomed in and runs of day-colored
//    dots when zoomed out.
// Block data comes from data/blocks.json and ASP holidays from
// data/holidays.json (both built by scripts/build_web_data.py).

// "New in 1.7.1", a parking sign that swings into the map's corner a moment
// after the page opens, every visit. The × swings it back out.
(function newSign() {
  const sign = document.querySelector(".new-sign");
  if (!sign) return;
  sign.hidden = false;
  // Space the post's holes so one falls behind each rivet: the rivets'
  // centers sit 0.95em inside the sign's top and bottom edges.
  const fitHoles = () => {
    const em = parseFloat(getComputedStyle(sign).fontSize);
    const span = sign.querySelector(".sign").offsetHeight - 1.9 * em;
    const gaps = Math.max(1, Math.round(span / (1.5 * em)));
    sign.style.setProperty("--hole-gap", `${span / gaps}px`);
  };
  fitHoles();
  addEventListener("resize", fitHoles);
  document.fonts?.ready.then(fitHoles);
  setTimeout(() => sign.classList.add("in"), 1200);
  sign.querySelector(".sign-close").addEventListener("click", () => {
    sign.classList.replace("in", "out");
    setTimeout(() => { sign.hidden = true; }, 350);
  });
})();

const DAYS = [
  { key: "MON",   short: "MON", letter: "M",  name: "Mon", css: "mon", color: "#3d85f5" },
  { key: "TUES",  short: "TUE", letter: "T",  name: "Tue", css: "tue", color: "#f5802e" },
  { key: "WED",   short: "WED", letter: "W",  name: "Wed", css: "wed", color: "#33c780" },
  { key: "THURS", short: "THU", letter: "TH", name: "Thu", css: "thu", color: "#ad52eb" },
  { key: "FRI",   short: "FRI", letter: "F",  name: "Fri", css: "fri", color: "#f04352" },
  { key: "SAT",   short: "SAT", letter: "SA", name: "Sat", css: "sat", color: "#f0bd1f" },
  { key: "SUN",   short: "SUN", letter: "SU", name: "Sun", css: "sun", color: "#4dc2e6" },
];
const DAY_INDEX = Object.fromEntries(DAYS.map((d, i) => [d.key, i]));

// Days-until-move scale, one step per day (7 = a week or more, or nothing
// scheduled). Same hand-tuned hue/saturation/brightness steps as the app.
const URGENCY = [
  [355, 0.82, 0.95], [12, 0.85, 0.96], [30, 0.88, 0.97], [48, 0.88, 0.97],
  [68, 0.80, 0.92], [88, 0.72, 0.86], [115, 0.66, 0.76], [140, 0.72, 0.64],
].map(([h, s, b]) => hsbToColor(h, s, b));
const MAX_LEVEL = URGENCY.length - 1;

// Day parking verdicts, in the app's meter colors and draw order (no parking on top).
const FREE = 0, PAID = 1, COMMERCIAL = 2, NO_PARKING = 3;
const VERDICT = [
  { label: "Free", ...URGENCY[MAX_LEVEL] },
  { label: "Paid", hex: "#3380ff", ink: "#fff" },
  { label: "Commercial", ...hsbToColor(24, 0.88, 0.96) },
  { label: "No parking", ...URGENCY[0] },
];
const STAY = 120;   // minutes: the stay day parking plans for, from now
// Which rule wins when two start together.
const STRICTNESS = { stopping: 5, standing: 4, parking: 3, cleaning: 2, commercial: 1, loading: 1, meter: 0 };
// Only commercial vehicles may be there: commercial meter hours, or a truck loading zone.
const COMMERCIAL_ONLY = new Set(["commercial", "loading"]);
// Holidays when meters, and most standing and stopping rules, are off too.
const MAJOR_HOLIDAYS = ["New Year", "Memorial Day", "Independence Day", "Labor Day", "Thanksgiving", "Christmas"];

const PILL_ZOOM = 15.5;   // pills + stripes at and above, dot runs below
const CLINTON_HILL = [-73.9662, 40.6885];
const FONT = 'ui-rounded, "SF Pro Rounded", "Nunito", system-ui, -apple-system, sans-serif';
const READOUTS = {
  countdown: "Tap any block to see when you'd have to move.",
  dayParking: "Tap any block to see if you can park there for the next 2 hours.",
  days: "Tap any block to see when street cleaning happens.",
};
const LAYERS = {
  days: ["stripes", "dots", "pills"],
  countdown: ["countdown-lines", "countdown-pills"],
  dayParking: ["day-lines", "day-pills"],
};

const readout = document.getElementById("readout");
let blocks = null;
let mode = "countdown";
let selected = -1;
let refreshTimer = null;

const map = new maplibregl.Map({
  container: "map",
  style: "https://tiles.openfreemap.org/styles/dark",
  center: CLINTON_HILL,
  zoom: 16.2,
  minZoom: 10,
  maxPitch: 0,
  maxBounds: [[-74.35, 40.45], [-73.6, 40.95]],
  attributionControl: { compact: true },
});
map.addControl(new maplibregl.NavigationControl({ visualizePitch: false }), "top-right");
map.addControl(new maplibregl.GeolocateControl({
  positionOptions: { enableHighAccuracy: true },
  fitBoundsOptions: { maxZoom: 16.5 },
}), "top-right");
map.touchPitch.disable();
// The card is sized by flex layout; keep the canvas matched to it.
new ResizeObserver(() => map.resize()).observe(map.getContainer());

const dataPromise = Promise.all([
  fetch("data/blocks.json?v=1.7.0").then((r) => r.json()),
  fetch("data/holidays.json").then((r) => (r.ok ? r.json() : [])).catch(() => []),
]).then(([data, holidays]) => decode(data, holidays));

map.on("load", async () => {
  blocks = await dataPromise;
  updateCountdowns();
  updateDayParking();
  tuneBasemap();
  addDayImages(blocks.keys);
  addCountdownImages();

  map.addSource("stripes", { type: "geojson", data: blocks.stripes });
  map.addSource("blocks", { type: "geojson", data: blocks.faces });

  // Lines sit above roads and buildings but under street names, so the names
  // stay legible.
  const layers = map.getStyle().layers;
  const firstLabel = (layers.find((l) => l.id.startsWith("highway_name"))
    ?? layers.find((l) => l.type === "symbol" && l.id.startsWith("place")))?.id;
  const lineWidth = (from) => ["interpolate", ["exponential", 2], ["zoom"],
    ...(from < PILL_ZOOM ? [10, 1, 13, 1.5] : []), PILL_ZOOM, 2.5, 17, 4, 18, 6, 19, 10, 20, 16];
  // Blocks with street cleaning; the rest only matter to day parking.
  const cleaned = ["==", ["get", "c"], 1];
  const symbolAlongStreet = (image) => ({
    "symbol-placement": "line-center",
    "icon-image": image,
    "icon-rotation-alignment": "map",
    "icon-keep-upright": true,
    "icon-padding": 3,
    "icon-size": ["interpolate", ["linear"], ["zoom"], PILL_ZOOM, 0.72, 16.5, 0.9, 17.5, 1],
  });

  map.addLayer({
    id: "selected",
    type: "line",
    source: "blocks",
    filter: ["==", ["get", "i"], -1],
    layout: { "line-cap": "round", "line-join": "round" },
    paint: {
      "line-color": "#ffffff",
      "line-opacity": 0.85,
      "line-width": ["interpolate", ["exponential", 2], ["zoom"], 12, 5, 15.5, 7, 18, 12, 20, 22],
      "line-blur": 1,
    },
  }, firstLabel);
  map.addLayer({
    id: "stripes",
    type: "line",
    source: "stripes",
    minzoom: PILL_ZOOM,
    layout: { "line-cap": "butt", "line-join": "round" },
    paint: {
      "line-color": ["match", ["get", "d"], ...DAYS.flatMap((d, i) => [i, d.color]), "#888"],
      "line-width": lineWidth(PILL_ZOOM),
    },
  }, firstLabel);
  map.addLayer({
    id: "countdown-lines",
    type: "line",
    source: "blocks",
    filter: cleaned,
    layout: {
      "line-cap": "butt",
      "line-join": "round",
      // Greener lines draw on top where lines overlap at far zoom.
      "line-sort-key": ["get", "u"],
      visibility: "none",
    },
    paint: {
      "line-color": ["match", ["get", "u"], ...URGENCY.flatMap((u, i) => [i, u.hex]), "#888"],
      "line-width": lineWidth(10),
    },
  }, firstLabel);
  map.addLayer({
    id: "day-lines",
    type: "line",
    source: "blocks",
    filter: [">=", ["get", "v"], 0],
    layout: {
      "line-cap": "butt",
      "line-join": "round",
      "line-sort-key": ["get", "v"],
      visibility: "none",
    },
    paint: {
      "line-color": ["match", ["get", "v"], ...VERDICT.flatMap((v, i) => [i, v.hex]), "#888"],
      "line-width": lineWidth(10),
    },
  }, firstLabel);
  map.addLayer({
    id: "dots",
    type: "symbol",
    source: "blocks",
    minzoom: 11.5,
    maxzoom: PILL_ZOOM,
    filter: cleaned,
    layout: {
      "symbol-placement": "line-center",
      "icon-image": ["concat", "dots:", ["get", "k"]],
      "icon-rotation-alignment": "map",
      "icon-allow-overlap": true,
      "icon-ignore-placement": true,
      "icon-size": ["interpolate", ["linear"], ["zoom"], 11.5, 0.35, 13, 0.55, 14.5, 0.8, PILL_ZOOM, 1],
    },
  });
  map.addLayer({
    id: "pills",
    type: "symbol",
    source: "blocks",
    filter: cleaned,
    minzoom: PILL_ZOOM,
    layout: symbolAlongStreet(["concat", "pill:", ["get", "k"]]),
  });
  map.addLayer({
    id: "countdown-pills",
    type: "symbol",
    source: "blocks",
    filter: cleaned,
    minzoom: PILL_ZOOM,
    layout: { ...symbolAlongStreet(["concat", "cd:", ["to-string", ["get", "u"]]]), visibility: "none" },
  });
  map.addLayer({
    id: "day-pills",
    type: "symbol",
    source: "blocks",
    filter: [">=", ["get", "v"], 0],
    minzoom: PILL_ZOOM,
    layout: { ...symbolAlongStreet(["get", "p"]), visibility: "none" },
  });

  const legend = document.querySelector(".legend.countdown");
  URGENCY.forEach((u, level) => {
    const chip = document.createElement("span");
    chip.className = "u";
    chip.style.background = u.hex;
    chip.style.color = u.ink;
    chip.textContent = level === MAX_LEVEL ? "7+" : String(level);
    legend.append(chip);
  });
  const dayLegend = document.querySelector(".legend.dayparking");
  VERDICT.forEach((v) => {
    const chip = document.createElement("span");
    chip.className = "u";
    chip.style.background = v.hex;
    chip.style.color = v.ink;
    chip.textContent = v.label;
    dayLegend.append(chip);
  });

  // Start with the attribution collapsed to its (i) button.
  map.getContainer().querySelector(".maplibregl-ctrl-attrib")?.classList.remove("maplibregl-compact-show");
  document.querySelectorAll(".modes button").forEach((button) => {
    button.addEventListener("click", () => setMode(button.dataset.mode));
  });
  setMode(mode);

  const tappable = Object.values(LAYERS).flat();
  map.on("click", (e) => {
    const r = 14;
    const hit = map.queryRenderedFeatures(
      [[e.point.x - r, e.point.y - r], [e.point.x + r, e.point.y + r]],
      { layers: LAYERS[mode] },
    ).find((f) => f.properties.i !== undefined);
    select(hit ? hit.properties.i : -1);
  });
  for (const layer of tappable) {
    map.on("mouseenter", layer, () => { map.getCanvas().style.cursor = "pointer"; });
    map.on("mouseleave", layer, () => { map.getCanvas().style.cursor = ""; });
  }
});

// ── Views ────────────────────────────────────────────────────────────────────

function setMode(next) {
  mode = next;
  for (const [view, ids] of Object.entries(LAYERS)) {
    for (const id of ids) map.setLayoutProperty(id, "visibility", view === mode ? "visible" : "none");
  }
  document.querySelectorAll(".modes button").forEach((b) => {
    b.setAttribute("aria-pressed", String(b.dataset.mode === mode));
  });
  document.querySelector(".legend.days").hidden = mode !== "days";
  document.querySelector(".legend.countdown").hidden = mode !== "countdown";
  document.querySelector(".legend.dayparking").hidden = mode !== "dayParking";

  // Countdowns shift at midnight and as restrictions end, and the next two
  // hours slide along with the clock; refresh while shown.
  clearInterval(refreshTimer);
  const update = { countdown: updateCountdowns, dayParking: updateDayParking }[mode];
  if (update) {
    if (update()) map.getSource("blocks").setData(blocks.faces);
    refreshTimer = setInterval(() => {
      if (update()) map.getSource("blocks").setData(blocks.faces);
      if (selected >= 0) select(selected);
    }, (mode === "dayParking" ? 1 : 5) * 60 * 1000);
  }
  if (selected >= 0) select(selected); else readout.textContent = READOUTS[mode];
}

// ── Countdowns ───────────────────────────────────────────────────────────────

/** Recomputes each block's days until move; returns whether any changed. */
function updateCountdowns() {
  const cal = nycCalendar(blocks.holidays);
  blocks.countdowns = blocks.ruleSets.map((rules) => nextRestriction(rules, cal));
  let changed = false;
  for (const f of blocks.faces.features) {
    const c = blocks.countdowns[f.properties.r];
    const level = Math.min(c ? c.days : MAX_LEVEL, MAX_LEVEL);
    if (f.properties.u !== level) {
      f.properties.u = level;
      changed = true;
    }
  }
  return changed;
}

// ── Day parking ──────────────────────────────────────────────────────────────

/** Recomputes each block's verdict for the next two hours; returns whether any changed. */
function updateDayParking() {
  const cal = nycCalendar(blocks.holidays);
  let changed = false;
  for (const f of blocks.faces.features) {
    const block = blocks.info[f.properties.i];
    const verdict = dayParkingVerdict(block.windows, block.meter, cal);
    block.verdict = verdict;
    const kind = verdict ? verdict.kind : -1;
    const image = verdict ? verdictPillImage(verdict, block.meter) : "";
    if (f.properties.v !== kind || f.properties.p !== image) {
      f.properties.v = kind;
      f.properties.p = image;
      changed = true;
    }
  }
  return changed;
}

/** Whether a rule is off on a day: cleaning on ASP holidays; meters, and
 *  standing, stopping and loading rules that don't run every day, on major holidays. */
function suspended(w, day) {
  if (w.kind === "cleaning") return day.holiday;
  if (w.kind === "meter" || w.kind === "commercial") return day.metersOff;
  return day.metersOff && (w.mask & 0x7f) !== 0x7f;
}

/** Free, paid, commercial-only or no parking for a stay of STAY minutes from
 *  now, mirroring the app: anything that means moving outranks the meter,
 *  as does a stay longer than the meter's limit. Null for blocks with no rules. */
function dayParkingVerdict(windows, meter, cal) {
  if (!windows.length) return null;
  const a = cal.minute, b = a + STAY;
  const spans = [];
  [[-1, cal.yesterday], [0, cal.days[0]], [1, cal.days[1]], [2, cal.days[2]]].forEach(([offset, day]) => {
    for (const w of windows) {
      if (!(w.mask & (1 << day.day)) || suspended(w, day)) continue;
      spans.push({ kind: w.kind, start: offset * 1440 + w.start, end: offset * 1440 + w.end });
    }
  });
  const soonest = (list) => list.reduce((best, s) => (!best || s.start < best.start
    || (s.start === best.start && STRICTNESS[s.kind] > STRICTNESS[best.kind]) ? s : best), null);
  const during = spans.filter((s) => s.kind !== "meter" && s.start < b && s.end > a);
  const rule = soonest(during.filter((s) => !COMMERCIAL_ONLY.has(s.kind))) ?? soonest(during);
  if (rule) return { kind: COMMERCIAL_ONLY.has(rule.kind) ? COMMERCIAL : NO_PARKING, rule, underway: rule.start <= a };

  // Meter hours, back-to-back windows run together.
  const paid = [];
  for (const s of spans.filter((s) => s.kind === "meter").sort((p, q) => p.start - q.start)) {
    const last = paid[paid.length - 1];
    if (last && s.start <= last.end) last.end = Math.max(last.end, s.end);
    else paid.push({ start: s.start, end: s.end });
  }
  const inStay = paid.filter((p) => p.start < b && p.end > a);
  if (inStay.length) {
    const limit = meter?.limit ?? 0;
    const over = limit > 0 && inStay.find((p) => Math.min(p.end, b) - Math.max(p.start, a) > limit);
    if (over) return { kind: NO_PARKING, limit, moveBy: Math.max(over.start, a) + limit };
    return { kind: PAID, from: inStay[0].start > a ? inStay[0].start : null, until: inStay[inStay.length - 1].end };
  }
  const next = spans.filter((s) => s.start >= b).reduce((m, s) => Math.min(m, s.start), Infinity);
  return { kind: FREE, until: Number.isFinite(next) ? next : null };
}

/** The pill's words: "FREE", the meter's "$2.50 · 2 HR", "COMMERCIAL",
 *  "LOADING", "NO PARKING" or "2 HR MAX". */
function verdictText(v, meter) {
  if (v.kind === FREE) return "FREE";
  if (v.kind === COMMERCIAL) return v.rule.kind === "loading" ? "LOADING" : "COMMERCIAL";
  if (v.kind === PAID) return [priceText(meter), limitText(meter?.limit)].filter(Boolean).join(" · ") || "PAID";
  return v.limit ? `${limitText(v.limit)} MAX` : "NO PARKING";
}

/** Draws each pill the first time it's needed; returns its image name. */
function verdictPillImage(v, meter) {
  const text = verdictText(v, meter);
  const name = `dp:${v.kind}:${text}`;
  if (!map.hasImage(name)) {
    const c = VERDICT[v.kind];
    map.addImage(name, drawPill([{ text, fill: c.hex, ink: c.ink }], RATIO), { pixelRatio: RATIO });
  }
  return name;
}

/** "$2", "$2.50" */
function priceText(meter) {
  const cents = meter?.firstHour;
  if (!cents) return "";
  return cents % 100 === 0 ? `$${cents / 100}` : `$${(cents / 100).toFixed(2)}`;
}

/** "2 HR", "30 MIN" */
function limitText(minutes) {
  if (!minutes) return "";
  return minutes % 60 === 0 ? `${minutes / 60} HR` : `${minutes} MIN`;
}

/** Today and the next seven days in New York, whatever the visitor's timezone,
 *  with yesterday for overnight rules still running. */
function nycCalendar(holidays) {
  const parts = Object.fromEntries(new Intl.DateTimeFormat("en-US", {
    timeZone: "America/New_York", year: "numeric", month: "numeric", day: "numeric",
    hour: "numeric", minute: "numeric", hourCycle: "h23",
  }).formatToParts(new Date()).map((p) => [p.type, Number(p.value)]));
  const day = (offset) => {
    const date = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + offset, 12));
    const name = holidays.get(date.toISOString().slice(0, 10));
    return {
      day: (date.getUTCDay() + 6) % 7,   // 0 = Monday
      holiday: name !== undefined,
      metersOff: name !== undefined && MAJOR_HOLIDAYS.some((h) => name.startsWith(h)),
    };
  };
  const days = [];
  for (let offset = 0; offset <= 7; offset++) days.push(day(offset));
  return { minute: parts.hour * 60 + parts.minute, days, yesterday: day(-1) };
}

/** Next restriction for a rule set, skipping holidays; null if none this week.
 *  A restriction still under way today counts as today (mirrors the app). */
function nextRestriction(rules, cal) {
  for (let offset = 0; offset < cal.days.length; offset++) {
    const { day, holiday } = cal.days[offset];
    if (holiday) continue;
    let best = null;
    for (const rule of rules) {
      if (!rule.days.includes(day) || rule.start === null) continue;
      if (offset === 0 && rule.end !== null) {
        const end = rule.end <= rule.start ? rule.end + 1440 : rule.end;
        if (cal.minute >= end) continue;
      }
      if (!best || rule.start < best.start) best = { days: offset, day, start: rule.start, end: rule.end };
    }
    if (best) return { ...best, now: offset === 0 && cal.minute >= best.start };
  }
  return null;
}

// ── Data ─────────────────────────────────────────────────────────────────────

function decode(data, holidayList) {
  const faces = [], stripes = [], info = [], keys = new Set();
  // Rule sets with days and times parsed once, for the countdown math.
  const ruleSets = data.rules.map((rules) => rules.map(([days, start, end]) => ({
    days: days.split(",").map((k) => DAY_INDEX[k]).filter((d) => d !== undefined),
    start: minutes(start),
    end: minutes(end),
  })));
  // Meter profiles and whole-block no standing / stopping / parking / loading, as move windows.
  const span = (kind) => ([mask, start, end]) => ({ kind, mask, start, end });
  const meters = (data.meters ?? []).map(([paid, commercial, limit, firstHour]) => ({
    windows: [...paid.map(span("meter")), ...commercial.map(span("commercial"))],
    limit,
    firstHour,
  }));
  const restrictions = (data.restrictions ?? []).map((set) => set.map(([kind, ...w]) =>
    span(["standing", "stopping", "loading", "parking"][kind])(w)));
  data.faces.forEach(([street, from, to, side, ruleSet, c, meterID = -1, restrictionsID = -1], i) => {
    let x = c[0], y = c[1];
    let coords = [[x / 1e5, y / 1e5]];
    for (let j = 2; j < c.length; j += 2) {
      x += c[j]; y += c[j + 1];
      coords.push([x / 1e5, y / 1e5]);
    }
    // Reading order (east-ish), so multi-day stripes run MON→SUN left to right.
    const [a, b] = [coords[0], coords[coords.length - 1]];
    if (b[0] < a[0] || (b[0] === a[0] && b[1] < a[1])) coords = coords.reverse();

    const rules = data.rules[ruleSet];
    const days = [...new Set(rules.flatMap((r) => r[0].split(",")))]
      .map((k) => DAY_INDEX[k]).filter((d) => d !== undefined).sort((p, q) => p - q);
    const key = days.map((d) => DAYS[d].key).join(",");
    if (days.length) keys.add(key);

    faces.push({ type: "Feature", properties: { k: key, i, r: ruleSet, c: days.length ? 1 : 0, u: MAX_LEVEL, v: -1, p: "" },
                 geometry: { type: "LineString", coordinates: coords } });
    if (days.length) {
      splitLine(coords, days.length).forEach((piece, n) => {
        stripes.push({ type: "Feature", properties: { d: days[n], i }, geometry: { type: "LineString", coordinates: piece } });
      });
    }
    const meter = meters[meterID] ?? null;
    const windows = [
      ...ruleSets[ruleSet].filter((r) => r.start !== null && r.end !== null).map((r) => ({
        kind: "cleaning",
        mask: r.days.reduce((m, d) => m | (1 << d), 0),
        start: r.start,
        end: r.end <= r.start ? r.end + 1440 : r.end,
      })),
      ...(restrictions[restrictionsID] ?? []),
      ...(meter?.windows ?? []),
    ];
    info[i] = { street: data.names[street], from: data.names[from], to: data.names[to], side, rules, ruleSet, meter, windows };
  });
  return {
    faces: { type: "FeatureCollection", features: faces },
    stripes: { type: "FeatureCollection", features: stripes },
    info,
    keys: [...keys],
    ruleSets,
    holidays: new Map(holidayList.map((h) => [h.date, h.name])),
  };
}

/** "8AM", "8:30AM" → minutes after midnight. */
function minutes(t) {
  const m = /^(\d{1,2})(?::(\d{2}))?\s*(AM|PM)$/i.exec(t.trim());
  if (!m) return null;
  return ((Number(m[1]) % 12) + (m[3].toUpperCase() === "PM" ? 12 : 0)) * 60 + Number(m[2] || 0);
}

/** Splits a [lon, lat] polyline into n consecutive pieces of equal length. */
function splitLine(coords, n) {
  if (n <= 1) return [coords];
  const k = Math.cos(coords[0][1] * Math.PI / 180);
  const cum = [0];
  for (let j = 1; j < coords.length; j++) {
    const dx = (coords[j][0] - coords[j - 1][0]) * k, dy = coords[j][1] - coords[j - 1][1];
    cum.push(cum[j - 1] + Math.hypot(dx, dy));
  }
  const total = cum[cum.length - 1];
  const at = (s) => {
    let j = 1;
    while (j < cum.length - 1 && cum[j] < s) j++;
    const span = cum[j] - cum[j - 1], t = span > 0 ? (s - cum[j - 1]) / span : 0;
    return [coords[j - 1][0] + (coords[j][0] - coords[j - 1][0]) * t,
            coords[j - 1][1] + (coords[j][1] - coords[j - 1][1]) * t];
  };
  const pieces = [];
  for (let p = 0; p < n; p++) {
    const s0 = total * p / n, s1 = total * (p + 1) / n;
    const piece = [at(s0)];
    for (let j = 1; j < coords.length - 1; j++) if (cum[j] > s0 && cum[j] < s1) piece.push(coords[j]);
    piece.push(at(s1));
    pieces.push(piece);
  }
  return pieces;
}

// ── Basemap ──────────────────────────────────────────────────────────────────

/** Lifts OpenFreeMap's near-black dark style toward a blue-gray palette like the
 *  app's Apple dark map, so streets read clearly under the colored lines. */
function tuneBasemap() {
  const paint = {
    background: { "background-color": "#16181e" },
    landuse_residential: { "fill-color": "#16181e", "fill-opacity": 1 },
    landuse_park: { "fill-color": "#15261e" },
    landcover_wood: { "fill-color": "#15261e" },
    water: { "fill-color": "#0f1b2b" },
    building: { "fill-color": "#1d2029", "fill-outline-color": "#252936" },
    highway_path: { "line-color": "#23262f" },
    highway_minor: { "line-color": "#2b2f3a", "line-opacity": 1 },
    highway_major_casing: { "line-color": "#343946" },
    highway_major_inner: { "line-color": "#2f3440" },
    highway_motorway_casing: { "line-color": "#3a3f4d" },
    highway_motorway_inner: { "line-color": "#333845" },
    highway_name_other: { "text-color": "#8b909c", "text-halo-color": "#16181e" },
    highway_name_motorway: { "text-color": "#8b909c" },
    water_name: { "text-color": "#4f6480" },
    place_suburb: { "text-color": "#a0a5b1", "text-halo-color": "#16181e" },
    place_other: { "text-color": "#8b909c", "text-halo-color": "#16181e" },
  };
  for (const [layer, props] of Object.entries(paint)) {
    if (!map.getLayer(layer)) continue;
    for (const [prop, value] of Object.entries(props)) map.setPaintProperty(layer, prop, value);
  }
}

// ── Pill and dot images ──────────────────────────────────────────────────────

const RATIO = Math.max(2, Math.ceil(window.devicePixelRatio || 1));

function addDayImages(keys) {
  for (const key of keys) {
    const days = key.split(",").map((k) => DAY_INDEX[k]);
    const label = (d) => (days.length <= 2 ? DAYS[d].short : DAYS[d].letter);
    const segments = days.map((d) => ({ text: label(d), fill: DAYS[d].color, ink: "#fff" }));
    map.addImage(`pill:${key}`, drawPill(segments, RATIO), { pixelRatio: RATIO });
    map.addImage(`dots:${key}`, drawDots(days, RATIO), { pixelRatio: RATIO });
  }
}

function addCountdownImages() {
  URGENCY.forEach((u, level) => {
    const segment = { text: countdownLabel(level), fill: u.hex, ink: u.ink };
    map.addImage(`cd:${level}`, drawPill([segment], RATIO), { pixelRatio: RATIO });
  });
}

function countdownLabel(level) {
  if (level >= MAX_LEVEL) return "7+ DAYS";
  return level === 0 ? "TODAY" : level === 1 ? "1 DAY" : `${level} DAYS`;
}

/** The app's pill: one colored segment per entry, in a capsule with a soft shadow. */
function drawPill(segments, r) {
  const font = `700 ${11 * r}px ${FONT}`;
  const ctx = document.createElement("canvas").getContext("2d");
  ctx.font = font;
  const widths = segments.map((s, i) => ctx.measureText(s.text).width
    + ((i === 0 ? 9 : 5) + (i === segments.length - 1 ? 9 : 5)) * r);
  const m = 3 * r, h = 21 * r, w = widths.reduce((a, b) => a + b, 0);
  const canvas = ctx.canvas;
  canvas.width = Math.ceil(w + 2 * m);
  canvas.height = Math.ceil(h + 2 * m);
  const c = canvas.getContext("2d");

  c.save();
  c.shadowColor = "rgba(0,0,0,0.35)";
  c.shadowBlur = 3 * r;
  c.shadowOffsetY = 1 * r;
  c.beginPath();
  c.roundRect(m, m, w, h, h / 2);
  c.fillStyle = "#000";
  c.fill();
  c.restore();

  c.save();
  c.beginPath();
  c.roundRect(m, m, w, h, h / 2);
  c.clip();
  let x = m;
  segments.forEach((s, i) => {
    c.fillStyle = s.fill;
    c.fillRect(x, m, widths[i] + 0.5, h);
    c.fillStyle = s.ink;
    c.font = font;
    c.textBaseline = "middle";
    c.fillText(s.text, x + (i === 0 ? 9 : 5) * r, m + h / 2 + 0.5 * r);
    x += widths[i];
  });
  c.restore();
  return c.getImageData(0, 0, canvas.width, canvas.height);
}

/** A row of day-colored dots, laid along the street by the symbol layer. */
function drawDots(days, r) {
  const d = 7 * r, gap = 3 * r, m = 1.5 * r;
  const canvas = document.createElement("canvas");
  canvas.width = Math.ceil(days.length * d + (days.length - 1) * gap + 2 * m);
  canvas.height = Math.ceil(d + 2 * m);
  const c = canvas.getContext("2d");
  days.forEach((day, i) => {
    c.beginPath();
    c.arc(m + d / 2 + i * (d + gap), m + d / 2, d / 2, 0, Math.PI * 2);
    c.fillStyle = DAYS[day].color;
    c.fill();
  });
  return c.getImageData(0, 0, canvas.width, canvas.height);
}

/** HSB → { hex, ink }, where ink is the text color that reads on it. */
function hsbToColor(h, s, v) {
  const f = (n) => {
    const k = (n + h / 60) % 6;
    return v - v * s * Math.max(0, Math.min(k, 4 - k, 1));
  };
  const [r, g, b] = [f(5), f(3), f(1)];
  const hex = "#" + [r, g, b].map((x) => Math.round(x * 255).toString(16).padStart(2, "0")).join("");
  const luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  return { hex, ink: luminance > 0.6 ? "rgba(0,0,0,0.8)" : "#fff" };
}

// ── Readout ──────────────────────────────────────────────────────────────────

const SIDES = { N: "north side", S: "south side", E: "east side", W: "west side" };

function select(i) {
  selected = i;
  map.setFilter("selected", ["==", ["get", "i"], i]);
  const block = i >= 0 ? blocks.info[i] : null;
  if (!block) {
    readout.textContent = READOUTS[mode];
    return;
  }
  const between = [block.from, block.to].filter(Boolean).map(titleCase).join(" → ");
  const where = [between, SIDES[block.side]].filter(Boolean).join(", ");
  const rules = block.rules.map(([days, start, end]) => {
    const list = days.split(",").map((k) => DAYS[DAY_INDEX[k]]).filter(Boolean);
    const pills = list.map((d) => `<span class="d ${d.css}">${list.length <= 2 ? d.short : d.letter}</span>`).join("");
    return `<span class="rule"><span class="pills">${pills}</span>${formatTime(start)}–${formatTime(end)}</span>`;
  }).join("");
  const move = mode === "countdown" ? `<span class="move">${moveText(blocks.countdowns[block.ruleSet])}</span>`
    : mode === "dayParking" ? `<span class="move">${stayText(block.verdict, block.meter)}</span>` : "";
  readout.innerHTML = `${escape(titleCase(block.street))}`
    + (where ? `<br><span class="where">${escape(where)}</span>` : "")
    + move
    + `<span class="rules">${rules}</span>`;
}

/** "Move by Tue 9:30am · in 4 days", with the block's countdown color. */
function moveText(c) {
  const level = Math.min(c ? c.days : MAX_LEVEL, MAX_LEVEL);
  const u = URGENCY[level];
  const chip = `<span class="u" style="background:${u.hex};color:${u.ink}">${countdownLabel(level)}</span>`;
  if (!c) return `${chip} No cleaning in the next week`;
  const time = clock(c.start);
  if (c.now) return `${chip} Cleaning now, until ${clock(c.end)}`;
  if (c.days === 0) return `${chip} Move by ${time} today`;
  if (c.days === 1) return `${chip} Move by ${time} tomorrow`;
  return `${chip} Move by ${DAYS[c.day].name} ${time}`;
}

/** "Free for the next 2 hours, until 7pm", "No parking · street cleaning 11am–12:30pm". */
function stayText(v, meter) {
  if (!v) return "No posted rules for the whole block";
  const c = VERDICT[v.kind];
  const chip = `<span class="u" style="background:${c.hex};color:${c.ink}">${verdictText(v, meter)}</span>`;
  const at = (m) => (m >= 1440 ? `${DAYS[(nycCalendar(blocks.holidays).days[0].day + Math.floor(m / 1440)) % 7].name} ` : "") + clock(m);
  switch (v.kind) {
    case FREE: return `${chip} Free for the next 2 hours` + (v.until !== null ? `, until ${at(v.until)}` : "");
    case PAID: return `${chip} ` + (v.from !== null ? `Paid from ${at(v.from)}` : `Paid until ${at(v.until)}`);
    case COMMERCIAL: {
      const r = v.rule;
      const what = r.kind === "loading" ? "Truck loading only" : "Commercial vehicles only";
      return `${chip} ${what} ` + (v.underway ? `until ${at(r.end)}` : `from ${at(r.start)}`);
    }
  }
  if (v.limit) return `${chip} ${limitText(v.limit).toLowerCase()} limit, move by ${at(v.moveBy)}`;
  const what = { cleaning: "Street cleaning", standing: "No standing", stopping: "No stopping", parking: "No parking" }[v.rule.kind];
  return `${chip} ${what} ` + (v.underway ? `until ${at(v.rule.end)}` : `${at(v.rule.start)}–${clock(v.rule.end)}`);
}

function clock(mins) {
  const h = Math.floor(mins / 60) % 24, m = mins % 60;
  const h12 = h % 12 === 0 ? 12 : h % 12;
  return `${h12}${m ? `:${String(m).padStart(2, "0")}` : ""}${h < 12 ? "am" : "pm"}`;
}

function titleCase(s) {
  return s.toLowerCase().replace(/\b[a-z]/g, (ch) => ch.toUpperCase());
}

function formatTime(t) {
  return t.replace(/(AM|PM)$/, (m) => m.toLowerCase());
}

function escape(s) {
  return s.replace(/[&<>"]/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[ch]));
}
