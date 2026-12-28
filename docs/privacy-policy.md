# Redunator Privacy Policy

**Effective date:** December 28, 2026
**Contact:** use the in-app feedback form (Settings → Feedback) or
open an issue at https://github.com/Mightiest-G/redunator/issues —
Redunator deliberately publishes no personal email address. For a
server-data deletion request, send your device ID through the
in-app feedback form (it goes to the Redunator server, not a public
page).

> Maintainer note (not part of the policy): `docs/privacy.html` is
> the same text ready to host; the backend serves it at
> `GET /privacy`. Keep the two in sync when either changes. Contact
> is in-app feedback + GitHub issues by design (2026-12-18): no
> personal email is published. A Play Store listing may still need
> a developer contact email in Play Console — that is a store
> setting, not this policy.

Redunator shows estimated red-light-camera ticket risk for Chicago
intersections. This policy explains, in plain language, what
information the app and its server handle, what they do not handle,
and where the honest limits are today. If anything here ever stops
matching how the app actually works, the policy will be updated and
the effective date above will change.

## The short version

- There are **no user accounts**: no name, no email, no password,
  no phone number is ever asked for.
- There is **no analytics, no advertising, and no tracking** in the
  app. No Firebase, no crash-reporting SDK, no ad SDK.
- Your **location** is used to find cameras near you and, if you
  turn them on, for proximity alerts and the morning digest.
  Coordinates are sent to the Redunator server when you ask for
  risk near you.
- **Saved routes** live on your phone. When you ask to save a
  route, the destination place you named is looked up in
  OpenStreetMap (Nominatim) and the route is drawn by a routing
  service (OSRM, or Google as a fallback) from a snapped camera
  intersection or named place — your raw GPS position is never
  sent for this.
- **"I got a ticket" reports** contain only the camera, the date
  and time, and the ticket type. Nothing that identifies you or
  your phone is sent or stored with a report.
- **Camera-status reports** (a camera is flashing, out, new, or
  removed) contain only the camera, the report type, and the time
  you saw it — the same rule, and they are only ever shown back as
  counts once at least three reports agree.
- Data is **never sold** and never shared for advertising.

## No accounts: the device ID and token

When the app first runs, it creates a random ID for your phone
(a UUID) and stores it on the phone. The app exchanges that ID
with the server for a signed token (valid 30 days, renewed
automatically) and sends the token with requests that need to know
"which phone is this" — for example your alert settings. The
server knows the random device ID, not who you are. Uninstalling
the app deletes the ID and token from the phone; a reinstall
creates a fresh, unrelated ID.

## Location

The app asks for location permission (including background
location, only used if you enable alerts that need it):

- **On the phone:** your position is used to show where you are on
  the map, warn you near high-risk cameras (proximity/geofence
  alerts), and pick the cameras for your morning digest. These
  checks run on the phone; there is no server push and no
  continuous location upload.
- **Sent to the Redunator server:** when you ask for risk near you
  (for example the live-risk or nearest-camera lookup), the app
  sends the latitude/longitude for that lookup so the server can
  find the nearest camera. If you save a proximity alert or file a
  spike report with a location, those coordinates are stored on
  the server under your random device ID (see "What the server
  stores" below).
- **Routes:** if you ask for route risk, the start and end points
  are sent to a routing service to draw the route — the public
  OSRM demo server first, or Google Directions as a fallback.
  Those services have their own privacy policies.
- **Saved routes:** if you ask to save a route to a named place
  ("save a route to Chicago Heights"), the destination words you
  said are sent to **Nominatim**, the OpenStreetMap place lookup,
  to find that place — only when you ask, never as you type, and
  the result is cached on your phone so the same place is not
  looked up again. The route itself is drawn by the routing
  service above (OSRM first, Google Directions fallback) from a
  start point that is either a place/camera you named or the
  **nearest public camera intersection** to you, worked out on
  your phone. **Your raw GPS position is never sent** to
  Nominatim or the routing service for a saved route; they see
  the destination words/point, that snapped or named start
  point, and your internet address, like any web request. The
  saved route — its name and the camera intersections it
  crosses — is stored **on your phone only**, shown in the
  Saved tab with the credit "© OpenStreetMap contributors"
  (the geocoding/routing data is OpenStreetMap data, ODbL), and
  checking a saved route later works offline from those saved
  intersections, sending nothing anywhere.
- **Map display:** online, the map itself is Google Maps, which
  handles map data under Google's privacy policy. If you download
  the optional offline Chicago map in Settings (61 MB, only when
  you tap Download), that file comes from Redunator's file storage
  on Cloudflare — Cloudflare sees the download request like any
  file host — and is then stored on your phone. The offline map
  data is OpenStreetMap data (© OpenStreetMap contributors, ODbL)
  rendered on-device; using it offline sends nothing anywhere.

You can deny or revoke location permission in Android settings;
the map and camera search still work, but near-you features will
not.

## Microphone and voice commands

Voice commands are an Exclusive feature, off until you use them:

- **Tap-to-talk:** tapping the microphone button starts one short
  listening session. Recognition runs **on your phone** (Android's
  on-device speech recognizer where available, offline-preferred
  otherwise). Redunator has no speech server and sends no audio
  anywhere.
- **Wake word ("hey Freda"):** off by default. If you turn it on
  in Settings, Redunator listens on-device for that phrase with a
  persistent notification showing the whole time. Everything it
  hears that is not the wake phrase is discarded immediately.
- **Nothing is recorded or stored.** Audio is never saved, and the
  text of a command exists only long enough to act on it. It is
  not sent to the Redunator server (the server only sees the same
  camera/risk lookups the touch interface makes). The one
  exception is the optional AI brain below, which sends the text
  of a planning request to a provider **you** choose and pay for.
- Microphone permission is asked at first use, never at install.
  Deny or revoke it in Android settings and everything else in
  the app still works by touch.

## Optional AI brain (your own provider key, or on-device)

Exclusive users can optionally set up an "AI brain" for planning
and explaining by voice ("plan my morning", "why is State and
79th high", "watch Columbus and Illinois", "get me to State and
79th by 9", "save a route to Chicago Heights"). It is **off by
default** and uses **your own** AI provider account: you pick the
provider, paste your own API key in Settings, and pay that
provider directly. Redunator ships no key, runs no brain server,
and never sees your bill. Direct voice commands (nearest camera,
risk at, digest) never use the brain and stay on-device.

- **Your key** is stored in the phone's secure storage (Android
  Keystore), never in ordinary app settings, and is sent only to
  the provider address you chose, as that provider's login. It is
  never sent to the Redunator server and never shown back in the
  app. Remove it any time in Settings → Brain → Remove key.
- **Exactly what is sent to your provider** when the brain wakes:
  your spoken request as text (recognition stays on the phone; no
  audio ever leaves), the current local time, your digest time,
  your saved-camera names, your watch-area names, and a short
  list of candidate camera names (public Chicago intersections)
  with their typical risk band. If the brain's first plan is
  invalid, one repair retry sends the same context plus the list
  of what was invalid.
- **Never sent to the provider:** your GPS coordinates or
  location history, your device ID, ticket reports, contacts, or
  anything from other apps. The nearest-camera answer is computed
  on the phone; the brain only asks for it.
- **Departure planning** ("get me to … by 9") is computed on
  your phone from hourly risk estimates. To check closures,
  events, and weather near the destination, the app asks the
  Redunator server about that **camera** using the camera's own
  public intersection coordinates — never your GPS position,
  which is used only on the phone for a rough drive-time
  estimate and is not sent to the server or your provider for
  planning. The computed plan is spoken to you and is never sent
  to your provider. Redunator advises departure and approach;
  your maps app does the navigation.
- **What the brain can do:** it only *proposes* actions from a
  fixed list (save/remove a camera, set an alert, watch an area,
  change the digest time, explain risk, plan a departure,
  save/check/rename/remove a saved route, and similar). For a
  saved route, the destination and route-name words reach your
  provider only as part of the spoken request above; the place
  lookup (Nominatim) and routing (OSRM/Google) described under
  Location are separate, happen on your phone, and never
  include your raw GPS position. Every proposal is checked on the phone against the real camera list;
  invalid actions are dropped and reported to you. Changes need
  your spoken "yes" first, every executed action is logged on the
  phone, and "undo that" reverses the last one. The vocabulary
  has no way to spend money, send messages, share your location,
  or delete your account or data.
- **Your provider's policy applies** to what you send them, the
  same as if you used their app or website directly. If you never
  set up a brain, none of this applies and nothing in this
  section ever leaves your phone.
- **On-device brain alternative:** instead of a provider, you can
  download a small open model (about 0.39–1.12 GB, size shown
  before you tap, from the model maker's official page, checksum
  verified) that runs entirely on your phone. With that option,
  your request, saved-camera names, and watch-area names are
  processed on the phone and **sent nowhere** — no provider, no
  key, works offline. The model file stays in the app's private
  storage until you delete it in Settings or remove the app.
  Departure planning still asks the Redunator server about the
  destination camera's public coordinates for closures, events,
  and weather, exactly as described above, and saving a route
  still does the Nominatim place lookup and OSRM/Google routing
  described under Location (destination words and snapped/named
  start point only, never raw GPS) — checking a saved route
  stays fully offline.

## "I got a ticket" reports

If you use the ticket-report feature, exactly three things are
sent and stored: **which camera, the date and time on the ticket,
and the ticket type** (red-light, speed, or other). The server
rejects any extra field, so a name, license plate, or location
cannot be attached to a report even by accident. Reports are used
in aggregate — counts by camera and hour — to check the risk model
against real tickets. Because a report carries no identity, there
is no way to look up or delete "your" report afterwards; that is
the trade-off that keeps it anonymous. To stop spam, the server
counts reports per internet address for one hour in memory only;
that address is never stored with the report.

## Camera-status reports

If you report a camera as flashing, out, new, or removed, exactly
three things are sent and stored: **which camera, the report type,
and the time you saw it**. No identity, device ID, location, note,
or submission time is stored, and the server rejects any extra
field. Reports are moderated by agreement: a camera and report
type are only shown — as a count, never as individual reports —
once at least three reports in seven days say the same thing.
Below that, nothing about the report is published. The same
in-memory spam counter as ticket reports applies, and that address
is never stored with the report. Because a report carries no
identity, there is no way to look up or delete "your" report
afterwards.

## What the server stores

Under your random device ID, only if you use the features:

- proximity-alert settings (coordinates, radius, threshold, and a
  name if you give one),
- spike reports (camera and/or coordinates, time, and a note if
  you write one — please do not put personal details in notes),
- feedback you send (text, optional rating/category),
- app settings you sync.

Ticket reports and camera-status reports are stored separately
with no device ID (above).
Saved intersections, saved routes (name and camera intersections),
and most settings live on your phone, not on the server.

**Honest limit — storage today:** the server currently runs on
temporary (ephemeral) storage. Server-side records above can be
wiped when the server is redeployed, until permanent database
storage is provisioned. Do not rely on the server as the only copy
of anything.

**Honest limit — server access today:** the prediction endpoints
(risk lookups, camera list, live risk) currently answer anyone who
knows the server address, with or without a token; they are
rate-limited per internet address. The device-specific endpoints
above always require your phone's token. A planned update will
require a token for the prediction endpoints too; this policy
will be updated when that switch is flipped.

**Server logs:** like most servers, ours logs each request's time,
path, result, and internet (IP) address, for operations and abuse
prevention. Logs are not used to track people and are not shared
for advertising. Log retention follows the hosting provider's
defaults.

## Other services the server talks to

To add live context (weather, traffic flow, bus activity, bike
share, nearby events), the server queries public/data services —
Open-Meteo, TomTom, HERE, the CTA BusTime feed, Divvy's public
feed, and Chicago open data. These lookups are about the camera's
area, made by the server with its own API keys; your device ID and
token are not sent to them. The app also asks the server whether a
newer app version exists; the server checks GitHub's release list
for that. The server itself is hosted on Google Cloud Run.

Subscriptions are not currently sold in the app. If paid tiers
launch later, purchase verification would involve Google Play, and
this policy will be updated before that happens.

## What we never do

- No selling or renting personal information.
- No advertising profiles, no cross-app tracking, no data brokers.
- No asking for your name, email, phone number, plate, or payment
  details in the app.
- No reading your contacts, photos, messages, or files.

## Your choices

- **Location:** grant, deny, or revoke in Android settings at any
  time.
- **Alerts/digest:** turn them off in the app's Settings.
- **Delete on-phone data:** uninstall the app, or clear its
  storage in Android settings. This removes the device ID, token,
  saved places, saved routes, and settings from the phone.
  A saved route can also be removed in the app (Saved tab, or
  "remove my … route" by voice with confirmation).
- **Delete server data:** there is no in-app delete button yet.
  Send your device ID through the in-app feedback form
  (Settings → Feedback) asking for deletion, and records tied to
  that device ID will be deleted. Anonymous ticket reports cannot
  be singled out for deletion (see above).

## Children

Redunator is a driving-information tool for adults. It is not
directed at children, and it collects no account information from
anyone.

## Security

Traffic between the app and the server uses HTTPS. Device tokens
are signed with a server secret that is never published. No system
is perfectly secure; the main protection here is how little
personal information exists to steal in the first place.

## Changes

If this policy changes, the new version will be posted at the same
place with a new effective date. Material changes (for example
turning on token enforcement for prediction endpoints, adding
permanent storage, or launching paid tiers) will be called out in
the app or release notes.
