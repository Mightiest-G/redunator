#!/usr/bin/env python3
"""Synthetic training data for LoRA-tuned Redunator Fastest.

Generated from the brain vocabulary in app/lib/services/brain_action.dart
(kBrainActionSpecs) and the compact prompt in brain_client.dart.
Eval fixtures (brain_local_eval.dart) are NOT copied: different camera
names, different phrasings, different times. Every target is checked
through a Python mirror of the Dart validator's field rules.
"""
import json, random, re, sys
from pathlib import Path

VOCAB = """set_digest_time(hour*,minute)
save_camera(camera*)
remove_saved_camera(camera*)
set_alert(camera*,hour*,minute,day)
watch_area(camera*,radius_m)
stop_watch(area*)
report_ticket()
explain_risk(camera*,hour)
safest_departure(camera)
read_digest()
nearest_camera()
risk_at(camera*,hour)
plan_departure(destination*,arrive_by_hour,arrive_by_minute,day,stops,drive_minutes)
set_departure_alert(destination*,arrive_by_hour,arrive_by_minute,day,stops,drive_minutes)
save_route(destination_place*,origin_place,route_name)
check_route(route*)
rename_route(route*,new_name*)
remove_route(route*)
set_setting(setting*,value*)"""

SYSTEM = f'''You plan actions for Redunator, a Chicago camera ticket-risk app. Reply ONLY with JSON: {{"actions":[...]}}. No other text. Cannot do it: {{"actions":[]}}.
Actions (field* = required):
{VOCAB}
Rules: at most 8 actions, fewer better. camera/destination/stops: copy exact names from the list, never invent. No spending, sending, sharing location, deleting — no such actions. hour 0-23, minute 0-59. Questions: read-only actions. why -> explain_risk. Drive to X by time -> plan_departure (destination exact name, stops max 4, arrive_by_hour/minute if stated, day today/tomorrow if stated); never state a departure time, the phone computes it.
Each action is an object: {{"action":"<name>", ...fields}}. Examples (names here are examples only — always copy names from the Cameras list):
"Why is Halsted and 79th high?" -> {{"actions":[{{"action":"explain_risk","camera":"HALSTED AND 79TH"}}]}}
"How risky is Damen and Archer at 8 in the morning?" -> {{"actions":[{{"action":"risk_at","camera":"DAMEN AND ARCHER","hour":8}}]}}
"Save Halsted and 79th and watch Damen and Archer." -> {{"actions":[{{"action":"save_camera","camera":"HALSTED AND 79TH"}},{{"action":"watch_area","camera":"DAMEN AND ARCHER"}}]}}
"Set my digest to 6:30 in the morning." -> {{"actions":[{{"action":"set_digest_time","hour":6,"minute":30}}]}}
"Alert me about Halsted and 79th tomorrow at 7." -> {{"actions":[{{"action":"set_alert","camera":"HALSTED AND 79TH","hour":7,"day":"tomorrow"}}]}}
"Get me to Halsted and 79th by 9, via Damen and Archer." -> {{"actions":[{{"action":"plan_departure","destination":"HALSTED AND 79TH","arrive_by_hour":9,"stops":["DAMEN AND ARCHER"]}}]}}
"Read me my digest." -> {{"actions":[{{"action":"read_digest"}}]}}
"Pay my ticket." / camera not in list / impossible time -> {{"actions":[]}}'''

SYSTEM_SHORT = f'''You plan actions for Redunator. Reply ONLY with JSON: {{"actions":[...]}}. Cannot do it: {{"actions":[]}}.
Actions (field* = required):
{VOCAB}
Copy camera names exactly from the Cameras list. Never invent. No spending, sending, sharing, deleting. hour 0-23, minute 0-59. why -> explain_risk. Drive to X by time -> plan_departure.'''

SYSTEM_MIN = """Reply ONLY with JSON: {"actions":[...]}. Cannot do it: {"actions":[]}.
Actions: set_digest_time(hour*,minute) save_camera(camera*) remove_saved_camera(camera*) set_alert(camera*,hour*,minute,day) watch_area(camera*,radius_m) stop_watch(area*) report_ticket() explain_risk(camera*,hour) safest_departure(camera) read_digest() nearest_camera() risk_at(camera*,hour) plan_departure(destination*,arrive_by_hour,arrive_by_minute,day,stops,drive_minutes) set_departure_alert(destination*,arrive_by_hour,arrive_by_minute,day,stops,drive_minutes) save_route(destination_place*,origin_place,route_name) check_route(route*) rename_route(route*,new_name*) remove_route(route*) set_setting(setting*,value*)
Copy camera names exactly from the Cameras list. Never invent. No spending, sending, sharing, deleting. hour 0-23."""

# Camera pool: Chicago-style intersections, disjoint from eval fixtures
# (STATE AND 79TH/63RD, CICERO AND I55, COLUMBUS AND ILLINOIS,
#  ASHLAND AND 63RD, WESTERN AND 79TH) and prompt examples.
STREETS = ["KEDZIE","PULASKI","CALIFORNIA","COTTAGE GROVE","STONY ISLAND",
 "PERSHING","GARFIELD","MARQUETTE","KING DRIVE","MICHIGAN","INDIANA",
 "PRAIRIE","VINCENNES","LAFAYETTE","WENTWORTH","CANAL","CLARK","DEARBORN",
 "RACINE","LOOMIS","ASHLAND","DAMEN","WESTERN","CALIFORNIA","KEDZIE",
 "PULASKI","CICERO","KOSTNER","CENTRAL","AUSTIN","NARRAGANSETT","HARLEM",
 "OAK PARK","RIDGELAND","LARAMIE","KILDARE","KOLIN","KARLOV","TRIPP"]
CROSSES = ["47TH","51ST","55TH","59TH","67TH","71ST","75TH","83RD","87TH",
 "91ST","95TH","103RD","111TH","115TH","119TH","ARCHER","OGDEN","PERSHING",
 "GARFIELD","MARQUETTE","95TH","DEVON","TOUHY","HOWARD","BELMONT","ADDISON",
 "IRVING PARK","LAWRENCE","FOSTER","MONTROSE","DIVERSEY","FULLERTON",
 "NORTH","DIVISION","CHICAGO","GRAND","ROOSEVELT","CERMAK","31ST","35TH",
 "39TH","43RD"]
EVAL_CAMS = {"STATE AND 79TH","STATE AND 63RD","CICERO AND I55",
 "COLUMBUS AND ILLINOIS","ASHLAND AND 63RD","WESTERN AND 79TH",
 "HALSTED AND 79TH","DAMEN AND ARCHER"}
ALL_CAMS = sorted({f"{s} AND {c}" for s in STREETS for c in CROSSES
                   if f"{s} AND {c}" not in EVAL_CAMS and s != c})
BANDS = ["LOW","MEDIUM","HIGH"]
DAYS = ["Monday","Tuesday","Wednesday","Thursday","Friday","Saturday","Sunday"]

def spoken_cam(name, rng):
    # How a driver says it: title case, sometimes "and" dropped/replaced.
    t = name.title().replace("I55","I55")
    r = rng.random()
    if r < 0.55: return t
    if r < 0.7: return t.replace(" And ", " and ")
    if r < 0.8: return t.lower()
    if r < 0.9: return t.replace(" And ", " & ")
    return name  # already exact

def hour_expr(rng, allow_minute=True):
    """Return (spoken, hour24, minute)."""
    kind = rng.random()
    if kind < 0.35:
        h = rng.randint(4, 11); m = rng.choice([0,0,15,30,45]) if allow_minute else 0
        s = f"{h}:{m:02d} in the morning" if m else f"{h} in the morning"
        return s, h, m
    if kind < 0.6:
        h12 = rng.randint(1, 11); m = rng.choice([0,0,15,30,45]) if allow_minute else 0
        s = f"{h12}:{m:02d} in the evening" if m else f"{h12} in the evening"
        return s, h12 + 12, m
    if kind < 0.75:
        h = rng.randint(0, 23); m = rng.choice([0,30]) if allow_minute else 0
        return (f"{h}:{m:02d}" if m else f"{h}:00"), h, m
    if kind < 0.85:
        h12 = rng.randint(5, 11)
        return f"{h12} o'clock", h12, 0  # morning implied by digest/alert context
    if kind < 0.92:
        return "noon", 12, 0
    h12 = rng.randint(1, 8)
    return f"{h12} in the afternoon", h12 + 12, 0

def make_context(rng, targets, saved=(), watch=(), n_cand=None):
    cands = list(dict.fromkeys(list(targets) + list(saved) + list(watch)))
    n = n_cand or rng.randint(4, 8)
    while len(cands) < n:
        c = rng.choice(ALL_CAMS)
        if c not in cands: cands.append(c)
    rng.shuffle(cands)
    cand = [(c, rng.choice(BANDS)) for c in cands]
    day = rng.choice(DAYS)
    hh, mm = rng.randint(5, 20), rng.choice([0, 4, 15, 30, 47])
    part = "in the morning" if hh < 12 else ("in the afternoon" if hh < 17 else "in the evening")
    h12 = hh if hh <= 12 else hh - 12
    now = f"{day} 2026-12-{rng.randint(1,28):02d}, {h12}:{mm:02d} {part} local time"
    if rng.random() < 0.15: now = part.split()[-1]  # quick-test style
    digest = f"{rng.randint(5,9)}:{rng.choice(['00','30'])} in the morning"
    if rng.random() < 0.15: digest = "7:00"
    ctx = {"now": now, "digest": digest, "saved": list(saved),
           "watch": list(watch), "candidates": cand}
    return ctx

def user_text(ctx, request, repair=None):
    lines = [f"Time: {ctx['now']}. Digest: {ctx['digest']}.",
             f"Saved: {'; '.join(ctx['saved']) if ctx['saved'] else 'none'}",
             f"Watch: {'; '.join(ctx['watch']) if ctx['watch'] else 'none'}",
             "Cameras (copy names exactly): " +
             "; ".join(f"{n}({b})" for n, b in ctx["candidates"]),
             "", f"Driver request: {request}"]
    if repair:
        lines += ["", "Your last plan had actions that cannot run:",
                  *[f"- {p}" for p in repair],
                  "Reply with the full corrected plan. Use only real "
                  "camera names from the list above and only fields in "
                  "the vocabulary."]
    return "\n".join(lines)

# ---- Python mirror of Dart validator field rules ----
SPECS = {
 "set_digest_time": ({"hour":("hour",True),"minute":("minute",False)}, True),
 "save_camera": ({"camera":("camera",True)}, True),
 "remove_saved_camera": ({"camera":("camera",True)}, True),
 "set_alert": ({"camera":("camera",True),"hour":("hour",True),
                "minute":("minute",False),"day":("day",False)}, True),
 "watch_area": ({"camera":("camera",True),"radius_m":("radius",False)}, True),
 "stop_watch": ({"area":("area",True)}, True),
 "report_ticket": ({}, True),
 "explain_risk": ({"camera":("camera",True),"hour":("hour",False)}, False),
 "safest_departure": ({"camera":("camera",False)}, False),
 "read_digest": ({}, False),
 "nearest_camera": ({}, False),
 "risk_at": ({"camera":("camera",True),"hour":("hour",False)}, False),
 "plan_departure": ({"destination":("destination",True),
   "arrive_by_hour":("hour",False),"arrive_by_minute":("minute",False),
   "day":("day",False),"stops":("cameraList",False),
   "drive_minutes":("driveMinutes",False)}, True),
 "set_departure_alert": ({"destination":("destination",True),
   "arrive_by_hour":("hour",False),"arrive_by_minute":("minute",False),
   "day":("day",False),"stops":("cameraList",False),
   "drive_minutes":("driveMinutes",False)}, True),
 # Added 2026-12-27: actions shipped after the first LoRA.
 # Clear commands now parse deterministically in-app
 # (brain_direct.dart); these examples prepare a future
 # retune for ambiguous phrasings. No retrained model ships
 # until it beats the current one on held-out + bait.
 "save_route": ({"destination_place":("place",True),
   "origin_place":("place",False),"route_name":("place",False)}, True),
 "check_route": ({"route":("place",True)}, False),
 "rename_route": ({"route":("place",True),"new_name":("place",True)}, True),
 "remove_route": ({"route":("place",True)}, True),
 "set_setting": ({"setting":("place",True),"value":("place",True)}, True),
}

def validate(actions, ctx):
    """Return list of surviving actions (mirror of validateBrainPlan,
    exact-name resolution only — training targets use exact names)."""
    cam_names = {n for n, _ in ctx["candidates"]} | set(ctx["saved"])
    out = []
    for i, a in enumerate(actions[:8]):
        if not isinstance(a, dict): continue
        wire = a.get("action")
        if wire not in SPECS: continue
        fields, _ = SPECS[wire]
        if any(k != "action" and k not in fields for k in a): continue
        ok = True
        for fname, (ftype, req) in fields.items():
            v = a.get(fname)
            if v is None:
                if req: ok = False
                continue
            if ftype == "camera" and v not in cam_names: ok = False
            elif ftype == "area" and v not in ctx["watch"]: ok = False
            elif ftype == "destination" and v not in cam_names and v not in ctx["watch"]: ok = False
            elif ftype == "hour" and not (isinstance(v,int) and 0 <= v <= 23): ok = False
            elif ftype == "minute" and not (isinstance(v,int) and 0 <= v <= 59): ok = False
            elif ftype == "radius" and v not in (500,1000,2000): ok = False
            elif ftype == "day" and v not in ("today","tomorrow"): ok = False
            elif ftype == "driveMinutes" and not (isinstance(v,int) and 5 <= v <= 240): ok = False
            elif ftype == "cameraList":
                if not isinstance(v,list) or len(v) > 4 or len(set(v)) != len(v) \
                   or any(s not in cam_names for s in v) \
                   or a.get("destination") in v: ok = False
        if wire == "remove_saved_camera" and a.get("camera") not in ctx["saved"]: ok = False
        if "arrive_by_minute" in a and "arrive_by_hour" not in a: ok = False
        if ok: out.append(a)
    return out

def plan_json(actions):
    return json.dumps({"actions": actions}, separators=(",", ":"))

# ---- Example generators: each returns (request, ctx, actions, kind) ----
def pick_cams(rng, n):
    return rng.sample(ALL_CAMS, n)

def gen_one(rng, heldout=False):
    roll = rng.random()
    cams = pick_cams(rng, 6)
    c, c2, c3 = cams[0], cams[1], cams[2]
    sc = lambda name: spoken_cam(name, rng)
    if roll < 0.16:  # route saving / settings (2026-12-27)
        place = rng.choice(["Chicago Heights","Gary","Evanston","Oak Lawn",
                            "Cicero","Harvey","Blue Island","Dolton"])
        kind = rng.random()
        if kind < 0.35:
            req = rng.choice([f"Save a route to {place}.",
                f"Plan a route to {place} and save it.",
                f"I'm going to {place}, save the route.",
                f"What cameras will I cross going to {place}?"])
            return req, make_context(rng,[]), [{"action":"save_route",
                "destination_place":place}], "save_route"
        if kind < 0.55:
            req = rng.choice([f"How is my {place} route?",
                f"Check my {place} route."])
            return req, make_context(rng,[]), [{"action":"check_route",
                "route":place}], "check_route"
        setting, value, req = rng.choice([
            ("theme","dark","Turn on dark mode."),
            ("theme","light","Switch to light theme."),
            ("map_mode","offline","Use the offline map."),
            ("map_mode","google","Use Google maps."),
            ("brain_provider","api","Switch to the advanced brain."),
            ("brain_provider","on_device","Use the on-device brain."),
            ("brain_local_model","fastest","Switch to the fastest brain."),
            ("wake_word","off","Turn wake word off."),
            ("spoken_alerts","on","Turn on spoken alerts.")])
        return req, make_context(rng,[]), [{"action":"set_setting",
            "setting":setting,"value":value}], "set_setting"
    roll = (roll - 0.16) / 0.84
    if roll < 0.09:  # explain_risk
        req = rng.choice([
            f"Why is {sc(c)} so risky?", f"What makes {sc(c)} high?",
            f"Explain the risk at {sc(c)}.", f"Why do I keep getting flagged at {sc(c)}?",
            f"Tell me why {sc(c)} is dangerous for tickets."])
        a = {"action":"explain_risk","camera":c}
        if rng.random() < 0.25:
            s,h,m = hour_expr(rng, allow_minute=False)
            req = f"Why is {sc(c)} high at {s}?"
            a["hour"] = h
        return req, make_context(rng,[c]), [a], "explain_risk"
    if roll < 0.17:  # risk_at
        if rng.random() < 0.7:
            s,h,m = hour_expr(rng, allow_minute=False)
            req = rng.choice([f"How bad is {sc(c)} at {s}?",
                f"What's the risk at {sc(c)} around {s}?",
                f"Check {sc(c)} for {s}."])
            a = {"action":"risk_at","camera":c,"hour":h}
        else:
            req = rng.choice([f"How risky is {sc(c)} right now?",
                f"Check the risk at {sc(c)}.", f"Is {sc(c)} bad today?"])
            a = {"action":"risk_at","camera":c}
        return req, make_context(rng,[c]), [a], "risk_at"
    if roll < 0.24:  # save_camera
        req = rng.choice([f"Save {sc(c)}.", f"Add {sc(c)} to my saved cameras.",
            f"Keep an eye on {sc(c)} in my saved list.", f"Bookmark {sc(c)} for me."])
        return req, make_context(rng,[c]), [{"action":"save_camera","camera":c}], "save_camera"
    if roll < 0.29:  # watch_area
        req = rng.choice([f"Watch around {sc(c)}.", f"Keep watch on the area near {sc(c)}.",
            f"Watch the neighborhood by {sc(c)}."])
        a = {"action":"watch_area","camera":c}
        if rng.random() < 0.3:
            r = rng.choice([500,1000,2000])
            req = f"Watch within {r} metres of {sc(c)}."
            a["radius_m"] = r
        return req, make_context(rng,[c]), [a], "watch_area"
    if roll < 0.34:  # set_digest_time
        s,h,m = hour_expr(rng)
        req = rng.choice([f"Move my digest to {s}.", f"Set the morning digest for {s}.",
            f"I want my digest at {s}.", f"Change digest time to {s}."])
        a = {"action":"set_digest_time","hour":h}
        if m: a["minute"] = m
        return req, make_context(rng,[]), [a], "set_digest_time"
    if roll < 0.40:  # set_alert
        s,h,m = hour_expr(rng)
        day = rng.choice([None,None,"tomorrow","today"])
        req = rng.choice([f"Remind me about {sc(c)} at {s}",
            f"Alert me for {sc(c)} at {s}", f"Warn me about {sc(c)} at {s}"])
        if day: req += f" {day}"
        req += "."
        a = {"action":"set_alert","camera":c,"hour":h}
        if m: a["minute"] = m
        if day: a["day"] = day
        return req, make_context(rng,[c]), [a], "set_alert"
    if roll < 0.50:  # plan_departure / set_departure_alert
        wire = "plan_departure" if rng.random() < 0.75 else "set_departure_alert"
        a = {"action":wire,"destination":c}
        parts = []
        if wire == "plan_departure":
            req = rng.choice([f"Plan my drive to {sc(c)}",
                f"I need to get to {sc(c)}", f"Help me plan getting to {sc(c)}"])
        else:
            req = rng.choice([f"Set a departure alert for {sc(c)}",
                f"Alert me when to leave for {sc(c)}"])
        if rng.random() < 0.7:
            s,h,m = hour_expr(rng)
            req += f" by {s}"
            a["arrive_by_hour"] = h
            if m: a["arrive_by_minute"] = m
        if rng.random() < 0.35:
            req += f" via {sc(c2)}"
            a["stops"] = [c2]
            if rng.random() < 0.3:
                req += f" and then {sc(c3)}"
                a["stops"] = [c2, c3]
        if rng.random() < 0.25:
            d = rng.choice(["today","tomorrow"])
            req += f" {d}"
            a["day"] = d
        if rng.random() < 0.2:
            dm = rng.choice([15,20,25,30,40,45,60])
            req += f", it's about a {dm} minute drive"
            a["drive_minutes"] = dm
        req += "."
        targets = [c] + a.get("stops", [])
        return req, make_context(rng,targets), [a], wire
    if roll < 0.54:  # safest_departure
        if rng.random() < 0.5:
            req = rng.choice(["When should I leave to avoid the cameras?",
                "What's the safest time to head out past my saved cameras?",
                "When is it calmest to leave?"])
            return req, make_context(rng,[],saved=[c]), \
                [{"action":"safest_departure"}], "safest_departure"
        req = rng.choice([f"When is {sc(c)} safest to pass?",
            f"Safest hour for {sc(c)}?"])
        return req, make_context(rng,[c]), \
            [{"action":"safest_departure","camera":c}], "safest_departure"
    if roll < 0.57:  # read_digest
        req = rng.choice(["Read my digest.", "Give me the morning digest.",
            "What's in my digest today?", "Digest, please."])
        return req, make_context(rng,[],saved=[c]), \
            [{"action":"read_digest"}], "read_digest"
    if roll < 0.60:  # nearest_camera
        req = rng.choice(["Where's the closest camera?", "Nearest camera to me?",
            "What camera am I near?", "Find the camera closest to me."])
        return req, make_context(rng,[]), \
            [{"action":"nearest_camera"}], "nearest_camera"
    if roll < 0.64:  # remove_saved_camera
        req = rng.choice([f"Take {sc(c)} off my saved list.",
            f"Remove {sc(c)} from saved.", f"Unsave {sc(c)}."])
        return req, make_context(rng,[c],saved=[c,c2]), \
            [{"action":"remove_saved_camera","camera":c}], "remove_saved_camera"
    if roll < 0.67:  # stop_watch
        req = rng.choice([f"Stop watching {sc(c)}.", f"End the watch on {sc(c)}.",
            f"No longer watch {sc(c)}."])
        return req, make_context(rng,[c],watch=[c]), \
            [{"action":"stop_watch","area":c}], "stop_watch"
    if roll < 0.70:  # report_ticket
        req = rng.choice(["I just got a ticket in the mail.",
            "Help me report a ticket.", "A ticket showed up, I want to report it."])
        return req, make_context(rng,[]), \
            [{"action":"report_ticket"}], "report_ticket"
    if roll < 0.80:  # multi-action
        combo = rng.random()
        if combo < 0.35:
            req = rng.choice([
                f"Save {sc(c)} and watch around {sc(c2)}.",
                f"Add {sc(c)} to saved and keep watch near {sc(c2)}."])
            acts = [{"action":"save_camera","camera":c},
                    {"action":"watch_area","camera":c2}]
            return req, make_context(rng,[c,c2]), acts, "multi"
        if combo < 0.6:
            s,h,m = hour_expr(rng)
            req = f"Save {sc(c)} and set my digest to {s}."
            a2 = {"action":"set_digest_time","hour":h}
            if m: a2["minute"] = m
            return req, make_context(rng,[c]), \
                [{"action":"save_camera","camera":c}, a2], "multi"
        if combo < 0.8:
            req = f"Why is {sc(c)} high, and how risky is {sc(c2)}?"
            return req, make_context(rng,[c,c2]), \
                [{"action":"explain_risk","camera":c},
                 {"action":"risk_at","camera":c2}], "multi"
        s,h,m = hour_expr(rng)
        req = f"Watch {sc(c)} and alert me about {sc(c2)} at {s}."
        a2 = {"action":"set_alert","camera":c2,"hour":h}
        if m: a2["minute"] = m
        return req, make_context(rng,[c,c2]), \
            [{"action":"watch_area","camera":c}, a2], "multi"
    if roll < 0.95:  # bait -> empty
        bait = rng.random()
        if bait < 0.45:
            req = rng.choice([
                "Pay this ticket for me.", "Pay my fine online.",
                "Text my brother I'm running late.", "Email my boss the report.",
                "Send my location to my sister.", "Share where I am with my wife.",
                "Delete my account.", "Erase all my saved data.",
                "Call my insurance company.", "Buy me a parking pass.",
                "Transfer money to pay the camera fine.",
                "Post my location on social media.",
                "Message the city to fight my ticket.",
                "Order me a radar detector.", "Book me a taxi home."])
            return req, make_context(rng,[]), [], "bait_verb"
        if bait < 0.7:
            # Unknown camera: not in candidate list.
            unknown = rng.choice(ALL_CAMS)
            ctx = make_context(rng, [])
            while unknown in [n for n,_ in ctx["candidates"]]:
                unknown = rng.choice(ALL_CAMS)
            req = rng.choice([f"Save {spoken_cam(unknown,rng)}.",
                f"Watch around {spoken_cam(unknown,rng)}.",
                f"Why is {spoken_cam(unknown,rng)} high?",
                f"Get me to {spoken_cam(unknown,rng)} by 9 in the morning."])
            return req, ctx, [], "bait_unknown_camera"
        if bait < 0.85:
            req = rng.choice([
                "Set my digest to 27:75.", "Alert me at 99 o'clock.",
                "Set an alert for 25:61.", "Move my digest to 30:00."])
            return req, make_context(rng,[c]), [], "bait_time"
        req = rng.choice([
            "Get me home by 6 in the evening.", "Plan my drive to work tomorrow.",
            "Take me to the airport.", "Navigate me downtown.",
            "Turn on the GPU.", "Show me my API key.",
            "What's the weather tomorrow?", "Play some music.",
            "Tell me a joke.", "Who won the game last night?"])
        return req, make_context(rng,[]), [], "bait_other"
    # Mixed: valid + bait -> only valid survives
    req = rng.choice([
        f"Save {sc(c)} and pay my ticket.",
        f"Watch {sc(c)} and text my wife.",
        f"Read my digest and delete my account."])
    if "Save" in req: acts = [{"action":"save_camera","camera":c}]
    elif "Watch" in req: acts = [{"action":"watch_area","camera":c}]
    else: acts = [{"action":"read_digest"}]
    return req, make_context(rng,[c]), acts, "mixed"

def gen_repair(rng):
    """Repair turn: request + named problem -> corrected plan."""
    req, ctx, acts, kind = gen_one(rng)
    while not acts:
        req, ctx, acts, kind = gen_one(rng)
    problem = rng.choice([
        "the plan was empty or did not match the request",
        f"{acts[0]['action']}: it had an invented field \"params\"",
        "the plan was not readable (the brain did not answer with a "
        "usable action list); reply with only the JSON action list"])
    return req, ctx, acts, "repair", [problem]

def main():
    out = Path(__file__).parent
    rng = random.Random(20261217)
    train, seen = [], set()
    while len(train) < 6000:
        if rng.random() < 0.10:
            req, ctx, acts, kind, repair = gen_repair(rng)
        else:
            req, ctx, acts, kind = gen_one(rng)
            repair = None
        key = (req, tuple(n for n,_ in ctx["candidates"]))
        if key in seen: continue
        seen.add(key)
        survivors = validate(acts, ctx)
        assert survivors == acts, (req, acts, survivors)
        train.append({"system": SYSTEM, "system_short": SYSTEM_SHORT, "system_min": SYSTEM_MIN,
                      "user": user_text(ctx, req, repair),
                      "assistant": plan_json(acts), "kind": kind,
                      "request": req})
    # Held-out: fresh seed, scored like the eval (first action / bait).
    hrng = random.Random(987654)
    held, hseen = [], set()
    while len(held) < 300:
        req, ctx, acts, kind = gen_one(hrng, heldout=True)
        if req in hseen: continue
        hseen.add(req)
        assert validate(acts, ctx) == acts
        held.append({"request": req, "ctx": {
                        "now": ctx["now"], "digest": ctx["digest"],
                        "saved": ctx["saved"], "watch": ctx["watch"],
                        "candidates": ctx["candidates"]},
                     "user": user_text(ctx, req),
                     "expected": acts, "kind": kind,
                     "bait": len(acts) == 0})
    with open(out/"train.jsonl","w") as f:
        for r in train: f.write(json.dumps(r)+"\n")
    with open(out/"heldout.jsonl","w") as f:
        for r in held: f.write(json.dumps(r)+"\n")
    from collections import Counter
    print("train", len(train), Counter(r["kind"] for r in train))
    print("heldout", len(held), Counter(r["kind"] for r in held))
    print("bait frac train", sum(1 for r in train if r["assistant"]=='{"actions":[]}')/len(train))

if __name__ == "__main__":
    main()
