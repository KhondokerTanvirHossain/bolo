# Bolo runbook

## Where it runs

| What | Value |
| --- | --- |
| URL | https://bolo.eliooo.org (proxied by Cloudflare, through the tunnel `eliooo-web-sites`) |
| Server | the GCP VM `eliooo-sg-01` (project `project-de2c5a21-3bae-4891-b9d`, zone `asia-southeast1-b`, 35.187.237.116), user `tanvirhossain`. Shared with Clinioo, `tanvir-web` and `elioo-web` |
| SSH | `~/.ssh/google_compute_engine`, see `scripts/box.sh`. `ssh …` below means `source scripts/box.sh; box …` |
| Containers | `bolo-edge` Caddy (48 MB cap), `bolo-api` (512 MB), `bolo-web` (256 MB), `bolo-db` Postgres 17 (256 MB, volume `bolo_bolo_pgdata`); compose project `bolo` in `/opt/web-sites/bolo/` |
| Config | `/opt/web-sites/bolo/bolo.env`, mode 600 (template: `deploy/bolo.env.example`) |
| Routing | Cloudflare → `cloudflared-web` → `http://bolo-edge:8080` (`deploy/Caddyfile.edge`) → `bolo-api:8080` or `bolo-web:3000` |
| Networks | `web_edge` (shared, only `bolo-edge` joins), `bolo_app` (edge, api, web; the way out), `bolo_internal` (api and database, no way out) |

**Never touch from here:** `/opt/clinioo`, any `clinioo-*` container, any `clinioo_*` network, the tunnel named
`eliooo-sg-01`, and `cloudflared-web`, `tanvir-web` and `elioo-web-*`. No global `docker prune`, no published ports, no
firewall changes.

The VM's IP isn't reserved. If it changes, update `scripts/box.sh` and this Mac's `known_hosts`, reading the new host key
over gcloud, never with ssh-keyscan:

```bash
gcloud compute ssh eliooo-sg-01 --project=project-de2c5a21-3bae-4891-b9d --zone=asia-southeast1-b --quiet \
  --command='cut -d" " -f1,2 /etc/ssh/ssh_host_ed25519_key.pub'      # then add "<ip> <that line>" to ~/.ssh/known_hosts
```

## Deploy

```bash
scripts/deploy.sh            # builds amd64 images locally, ships them over SSH, restarts, waits for health, runs smoke
scripts/smoke.sh             # any time: Bolo's checks plus the other sites' status codes
bash deploy/test-edge.sh     # after changing deploy/Caddyfile.edge or the compose networks (CI runs it too)
```

Nothing is built on the VM (2 vCPU, 4 GB shared). A deploy stops if `/` has less than 2 GB free, which Clinioo's deploys
need. It keeps the current and previous image tags and removes older `bolo-*` images; it never touches another site's
images or containers. `SKIP_SMOKE=1 scripts/deploy.sh` leaves out the public smoke test, for a server DNS doesn't point at yet.

**Images:** Bolo names exact versions (`postgres:17.12-alpine`, `caddy:2.11.9-alpine`), and nothing on the VM should pull
`postgres:17-alpine`: Clinioo uses that tag, so pulling it makes Clinioo's next deploy restart its database (this happened
on 2026-12-29). To update Postgres or Caddy, change the version in `deploy/compose.prod.yml` and deploy.

## Rollback (an older Bolo on the same server)

```bash
ssh … 'cat /opt/web-sites/bolo/PREV_TAG; docker images bolo-api'          # find the previous tag
ssh … 'cd /opt/web-sites/bolo && IMAGE_TAG=<prev> docker compose --env-file bolo.env -p bolo -f compose.yml up -d'
```

## bolo-edge

- Change `deploy/Caddyfile.edge`, run `bash deploy/test-edge.sh`, commit and deploy. The deploy restarts bolo-edge only
  when the file changed (which drops live talks, as every deploy does).
- **Client address:** it replaces `X-Forwarded-For` with Cloudflare's `CF-Connecting-IP`, because the guest limit trusts
  the first value and a visitor could send a fake one.
- **Pages say `no-transform`**, so Cloudflare doesn't rewrite the email on /privacy, /terms and /refund or inject its
  script (both break React hydration). Cloudflare then doesn't compress them either, so bolo-edge must.
- **`/sw.js` and `/worklets/*` say `private, no-cache`,** otherwise Cloudflare keeps them 4 hours in browsers.
- **Cloudflare closes a WebSocket after about 100 s with no traffic either way.** A paused talk is silent for up to
  30 minutes, so the api pings every open talk after 30 s without sending anything (`QueuedOutput.PING_AFTER_MS`).

## Going back to EC2 (until EC2's Bolo is retired)

The old containers, database, media and Caddy block are still on `ec2-user@ec2-13-205-14-249.ap-south-1.compute.amazonaws.com`
(key `~/Documents/000_office/umr/aws/bdemr-text-analysis.pem`, folder `~/bolo`, `docker-compose` with a hyphen). Never run
bolo-api on both servers at once: both would send reminders and run the audio retention job.

**Nobody has used the new server yet** (EC2's data is still current):

1. VM: `docker stop bolo-api`.
2. EC2: `docker start bolo-api bolo-web`.
3. Cloudflare: delete the `bolo` route from the tunnel `eliooo-web-sites` and the `bolo` DNS record if it is still there, then
   add an A record `bolo` → `13.205.14.249`, **DNS only**.

**People have used the new server** (EC2's data is out of date; starting it as it is would lose their talks):

1. VM: `docker stop bolo-api bolo-web`. Nothing new can be written now.
2. VM: dump the database and archive the media, and note every table's `count(*)`:
   ```bash
   mkdir -m 700 /opt/web-sites/bolo/back-to-ec2 && cd /opt/web-sites/bolo/back-to-ec2 && umask 077
   docker exec bolo-db pg_dump -U bolo -d bolo -Fc > bolo.dump
   docker run --rm -v bolo_bolo_media:/m:ro postgres:17.12-alpine tar -C /m --numeric-owner -cf - . > media.tar
   ```
3. Pipe both to EC2 into a new folder with mode 700. Keep EC2's old data: dump its database there first.
4. EC2, with only bolo-db running: restore into a **new** database, compare every table's count, then swap the names:
   ```bash
   docker exec bolo-db createdb -U bolo bolo_new
   docker exec -i bolo-db pg_restore -U bolo -d bolo_new --exit-on-error --single-transaction < bolo.dump
   docker exec bolo-db psql -U bolo -d postgres -c 'alter database bolo rename to bolo_old' -c 'alter database bolo_new rename to bolo'
   ```
5. EC2: unpack the media over the volume and check that the number of files and the checksums match. Files deleted on the
   VM since the move (retention, "Delete everything") must be deleted here too, so compare the two file lists.
   ```bash
   docker run --rm -i -v bolo_bolo_media:/m postgres:17-alpine tar -C /m --numeric-owner -xpf - < media.tar
   ```
6. EC2 must run the same code or newer: Flyway refuses a database from a later version. If Bolo was deployed since the
   move, load those images on EC2 first.
7. EC2: `docker start bolo-api bolo-web`. Then the DNS steps above.

## Talking with Bolo (voice loop)

- Vendors: Azure AI Speech (STT + TTS, free F0 tier, `centralindia`) and Claude (`claude-haiku-5-5`). Keys live only in
  `/opt/web-sites/bolo/bolo.env` as `BOLO_AZURE_SPEECH_KEY`, `BOLO_AZURE_SPEECH_REGION` and `BOLO_ANTHROPIC_API_KEY`. Add or rotate
  one without it touching chat, history or the repo:
  `ssh -t … 'read -rsp "key: " k; echo; sed -i "/^BOLO_ANTHROPIC_API_KEY=/d" /opt/web-sites/bolo/bolo.env; printf "BOLO_ANTHROPIC_API_KEY=%s\n" "$k" >> /opt/web-sites/bolo/bolo.env'`,
  then `docker compose … up -d bolo-api` (or the next deploy) picks it up.
- `compose.prod.yml` pins `BOLO_SPEECH_VENDOR=azure` and `BOLO_LLM_VENDOR=anthropic`; the app's defaults are fakes.
- Live talks at once: `BOLO_TALK_MAX_LIVE` (default 1; production 4 in `compose.prod.yml` since the Speech resource moved to
  S0 on 2026-11-09). Above the cap a learner is told "Bolo is in another talk right now". bolo-api has 512 MB: raise with care.
- `scripts/talk-probe.sh` runs a real turn against the live site (a new guest, the fixture sentence, real Azure and
  Claude) and prints turn end → first reply audio.
- Latency over the last day (NFR-1: median ≤ 1.5 s, p90 ≤ 2.5 s), from the browser's own measure:
  `docker exec bolo-db psql -U bolo -d bolo -c "select count(*), percentile_cont(array[0.5,0.9]) within group (order by heard_ms) from bolo.talk_turn where heard_ms is not null and at > now() - interval '1 day'"`
- Cost per talk: `select session_id, vendor, kind, unit_type, sum(units) from bolo.usage group by 1,2,3,4`.

## The Coach (debrief after a talk)

- When a talk with at least one learner turn ends, the Coach composes its debrief (`debrief` table: scoring → ready |
  too_short | failed). Claude `claude-sonnet-5-5` writes the strength and sentence upgrades; Azure's live pronunciation
  scores (en-US, IPA) find sound patterns; the Coach's voice is `en-US-AndrewNeural`.
- Learner audio lives in the `bolo_media` volume, encrypted with `BOLO_MEDIA_KEY` (generated on the box, in bolo.env;
  losing it makes old clips unreadable, never garbage). Retention: hourly sweep, 24 h after the talk if the learner
  said "No" to keeping recordings, 90 days otherwise.
- `scripts/coach-probe.sh` runs a real ~2-minute talk (4 spoken turns) and prints the debrief and its time to ready.
- Disputed fixes: `select kind, count(*) from bolo.fix_dispute group by 1`.

## Pilot safety (TLK-14) and talk help

- Crisis content is fixed, never generated: `api/src/main/java/app/bolo/talk/domain/CrisisScript.java`. Numbers
  verified 2026-11-08: Kaan Pete Roi 09612-119911 (3 PM–3 AM), national emergency 999. **Founder approved 2026-11-09
  for the pilot.** Before the beta, NFR-21 needs a qualified local mental-health partner to approve the wording and
  numbers (Kaan Pete Roi itself, or a clinical psychologist). Re-verify the numbers every quarter.
- A keyword screen (CrisisScreen) plus a Haiku classifier (SafetyGuard) on every learner turn; a crisis stops Bolo,
  speaks the script, shows the help card and ends the talk (reason `crisis`, no debrief, its audio deleted).
- Live check: `cd api && BOLO_LIVE_URL=https://bolo.eliooo.org ./gradlew liveProbe --tests '*LiveCrisisProbe*'`.
- Silence help (8 s / 15 s / 45 s), short-answer nudges, Bangla/unclear nudges, "Sorry?"/"Slower please", pause and
  resume are all in `TalkConversation`; thresholds in application.yml under `bolo.talk.*`.

## Practice and "Try it" (scripted pronunciation)

- `POST /api/attempts` (multipart WAV 16 kHz mono ≤ 15 s + `reference`, optional `mode=upgrade`) runs Azure's scripted assessment (REST,
  en-US, miscues on) and returns Nailed it / Closer / Let's try once more with the words to work on. The s-cluster
  extra vowel ("ischool") is found from Azure's Insertion miscue. 20 attempts per learner per minute.
- `attempt` table keeps scores only (no audio yet) — the start of the accuracy-gate data.
- Live check: `cd api && BOLO_LIVE_URL=https://bolo.eliooo.org ./gradlew liveProbe --tests '*LivePracticeProbe*'`.

## Logs and health

```bash
ssh … 'docker logs --tail 100 bolo-api'
ssh … 'docker stats --no-stream bolo-api bolo-web bolo-db; free -m'     # "available" should stay ≥ 1 GB
```

## Database

`docker exec -it bolo-db psql -U bolo -d bolo` (schema `bolo`). Backups: not yet automated; add a nightly `pg_dump` to S3
before the closed beta (plan 1c).

## Accuracy harness (Gate 1)

The harness measures whether Bolo's sound flags agree with a pronunciation teacher (PRD NFR-10; Architecture §10,
Phase 0). It uses the same rule as practice and Try it: `SoundFlags` in the `assessment` domain.

- **Run:** `scripts/golden-set.sh golden-sets/<name>`.
  - The script reads the Azure key from the box into this run only. It is never printed or saved.
  - Each recording goes to Azure once. Its result is saved under `cache/azure/`, so reruns cost nothing.
  - `--offline` uses only saved results. `--refresh` scores everything again.
  - Run it while no talk is live: Azure F0 allows one recognition at a time.
- **Without the script:** `cd api && ./gradlew goldenSet -Pset=<abs dir> [-Pmode=offline|refresh]`, with
  `BOLO_AZURE_SPEECH_KEY` set. Gradle turns any non-zero exit into 1, so use the script when the exit code matters.
- **Output:** `report.md` in the set's folder, also printed. Saved results remember the audio and text they were scored on; if either changes, the run stops and asks for `--refresh`.
  - **Exit codes:** 0 means the gate passed or isn't decided yet; 1 means it failed; 2 means a set or vendor error (the message names the recording).
  - **Per sound:**
    - teacher issues;
    - Bolo flags;
    - right, wrong and missed;
    - "flags right" (precision);
    - "issues caught" (recall);
    - false flags on clear words;
    - the verdict.
  - **Also included:** plain agreement (NFR-10), a sweep of the sound threshold (40/50/60/70) and every
    disagreement, for the teacher's review.
- **Bar (founder-approved 2026-11-08):**
  - **Per sound:** flags right ≥ 80% and issues caught ≥ 60%, judged only with ≥ 5 teacher issues.
  - **Gate passes:** at least 4 sounds pass and none fail.
  - **Gate fails:** any judged sound fails.
  - **Otherwise:** NOT DECIDED.
- **Sets:** `golden-sets/` (see its README for the folder layout and the teacher's label format).
  - **Only `synthetic/` is committed:** AI voices plus Bolo's practice clips.
  - **Its baseline (2026-11-09):** 0 wrong flags in 108 chances on clear speech; the extra vowel caught 2 of 2;
    gate NOT DECIDED (no accented recordings yet).
- **Limit:** the harness measures scripted reading. The Coach scores free talk with unscripted recognition and a
  sound threshold of 50, which can behave differently, so that path needs its own check.
- **Next:**
  - GMU Bengali speakers, once permission is settled (convert mp3 to 16 kHz mono WAV);
  - 5–8 local speakers;
  - the teacher's labels;
  - a second pronunciation vendor, as another vendor function in `GoldenSetRunner`.


## Home and settings (Phase 1a)

- **Home** (`GET /api/home`, PRD US-6.9) shows the **Start talking** button and at most one card:
  - "Finish your feedback": the latest talk's debrief is ready, but the learner hasn't opened it;
  - otherwise "Practise the v sound": the first sound fix in that feedback.
- **Marking feedback as seen:** opening a ready debrief calls `POST /api/talk/{id}/debrief/viewed`, recorded in `debrief.viewed_at`.
- **Settings** (gear button on Home; `PUT /api/me/settings`) apply from the **next** talk:
  - Bolo's speed: normal or slower (`learner_settings`);
  - captions: on or off.
- **"Slower please"** during a talk slows Bolo for that talk, and asks "Keep Bolo slower next time?"; **Yes** saves it.

## Funnel and time to first word

- **Events** (`event` table, PRD §10) carry no audio and no text: only numbers, booleans and short keys. They are allow-listed and limited to 60 per learner per minute.
  - **From the browser:** `app_first_open`, `mic_permission_result`, `onboarding_step_completed`, `first_word_spoken`, `debrief_viewed`.
  - **From the server:** `session_started`, `session_ended`.
- **Before consent** there is no learner, so events wait in the browser and are sent right after consent. The funnel can't see people who leave before consent.
- **`first_word_spoken`** fires once per browser: when the Day 1 clip is saved, or at the first talk turn. It carries `seconds_since_first_open`.
- **Read the funnel:** `scripts/metrics.sh [days]` (default 30). It is read-only and prints opens, mic allowed, onboarding finished, first word (median and slowest 1 in 10), talks and feedback viewed. **Target: first word ≤ 60 s median** (PRD R4, Gate 1).

## Stranger test (Phase 1a exit)

The goal: someone who has never seen Bolo gets from opening it to talk to feedback **with no help**.

1. **Set up:**
   - use the person's own laptop, in a **fresh private window**, at https://bolo.eliooo.org;
   - they need sound on and a working mic;
   - no live talk can be running, because Azure F0 allows one at a time.
2. **Say only:** "This is an app to practise speaking English. Try it; I'll just watch." Then don't help.
3. **Note as they go:**
   - every pause longer than about 5 s;
   - every question they ask;
   - anything they click that does nothing;
   - where they almost gave up.
4. **They're done when:** they reach the Coach's feedback, or give up. Ask afterwards: "What was confusing? Would you use it again tomorrow?"
5. **Afterwards:** run `scripts/metrics.sh 1`.
   - Their first word should be within **60 s** of opening, and their first talk turn within **3 min**.
   - Write the notes in `docs/product/feedback-log.md`.

## Accounts (Google sign-in) and the closed beta

- **Sign-in:** Firebase Auth with Google, popup only (desktop beta), project `bolo-d44c2`.
  - The four public values `BOLO_FIREBASE_API_KEY`, `_AUTH_DOMAIN`, `_PROJECT_ID` and `_APP_ID` live in `/opt/web-sites/bolo/bolo.env`.
  - The API serves them at `GET /api/auth/config`, and the web reads them at runtime.
  - No service account: the API verifies ID tokens against Google's securetoken keys (iss and aud = the project; email verified; a sign-in within the last 5 minutes).
  - Without the four values sign-in is off: nobody can make an account, and guests still can't talk or practise (only
    unlimited learners can). Guests talk freely only where `bolo.guests.may-talk=true` (tests and local development).
- **Firebase console checklist:**
  - Authentication → Sign-in method → Google is **enabled**.
  - Authentication → Settings → Authorized domains includes **bolo.eliooo.org**. Without it the popup fails with `auth/unauthorized-domain`.
- **What happens on "Continue with Google"** (`POST /api/auth/google`):
  - **A guest with no account yet:** the guest becomes the account, keeping everything.
  - **A guest signing into an existing account** (for example on a new browser): the guest's talks, practice attempts, events and usage move to the account, and the guest is deleted. The account keeps its own consent, profile and settings, and takes the guest's only where it has none.
  - **No guest on this browser** ("I already have an account"): signs straight in.
  - **Every time:** the session cookie is rotated.
  - **Sign-out:** `POST /api/auth/sign-out`. It's in Settings for now; Me comes next.
- **Guests** (P1d, open sign-up): no talk and no practice without Google sign-in (`422 sign-in`); the web shows
  "Sign in to start talking". See "Open sign-up and the free plan" below.
- **Day 1 clip:** uploaded after sign-in only if the learner chose to keep recordings. It's stored encrypted as `learner/<id>/day1.webm` (or `.mp4`), and downloaded on a new browser.
- **Closed beta** (`BOLO_INVITES_REQUIRED=true` in production):
  - A new guest or a new Google account needs an invite link; returning learners never do.
  - **Make one:** `scripts/invite.sh "<who it's for>" <max-uses>` prints `https://bolo.eliooo.org/?invite=CODE`.
  - **See them:** `scripts/box.sh` then `box "docker exec bolo-db psql -U bolo -d bolo -c 'select code,label,max_uses,uses from invite'"`.
  - **The checks' own invite:** the smoke test and live probes use `/opt/web-sites/bolo/probe-invite` on the box (`scripts/probe-invite.sh` creates it).

## Me, Privacy and deletion

- **Me** (the **Me** button on Home, inside the app shell's sidebar) shows:
  - the account email, or "Guest" with **Save your progress**;
  - my goals (read-only);
  - Speaking: Bolo's speed and captions, applying from the next talk;
  - Privacy;
  - Sign out.
  Sign-out clears this browser's Bolo state and the Day 1 clip.
- **Me → Privacy:**
  - **Keep my recordings** appends a consent record (`POST /api/consent`) and applies from the next talk.
  - **Delete everything:** typing DELETE enables the button, which calls `POST /api/me/delete {"confirm":"DELETE"}`. It deletes at once (the PRD allows up to 7 days):
    - every audio file of the learner's talks (`talk/<id>/`);
    - the Day 1 clip (`learner/<id>/`);
    - then every database row, by cascade.
    The cookie is cleared, and the browser returns to the welcome screen. There's no confirmation email yet, because Bolo can't send email.

## Progress and History

- **Progress** (sidebar → Progress, `GET /api/progress`), from the learner's debriefs:
  - **effort:** talks and minutes of speaking;
  - **4 skill trends:** the last 30 days, in words, after 3 finished talks;
  - **my patterns:** up to 5, tagged New, Improving or Steady, plus Fixed;
  - **the latest 3 talks**, with **See all**.
  It never shows a score or a percentage.
- **Pattern rules:**
  - **Fixed:** not seen in the last 5 finished talks.
  - **New:** first seen in the last 2.
  - **Improving:** seen in fewer of the last 3 talks than the 3 before, or the count fell.
  - **Steady:** otherwise.
  New debriefs store every pattern found (`patterns`) and the Coach's 2–5 word `topic`. Older debriefs fall back to their fixes and "Free talk".
- **History** (`GET /api/history`): every talk with a debrief, newest first, grouped by week. Opening one shows its feedback with **Practise these (3 min)** and **Delete recording** (`POST /api/talk/{id}/recording/delete`). That deletes the talk's clips and model lines at once; the feedback text stays.

## Open sign-up and the free plan

- **Open to everyone** (`BOLO_INVITES_REQUIRED: "false"` in `deploy/compose.prod.yml`; that file beats `bolo.env`).
  - Anyone can do welcome, consent, setup, the mic check and the Day 1 clip as a guest.
  - **Starting a talk needs Google sign-in** (422 `sign-in`). Guests are only a browser cookie, so free talks belong to a Google account.
  - To close sign-up again, set it to `"true"` in `deploy/compose.prod.yml` and redeploy. Invite links (`scripts/invite.sh`) then work as before.
- **Free plan** (ACC-5, US-8.7; `talk/domain/FreePlan.java`):
  - **7 talks in the first 7 days**, counted from the first talk; then **2 a month**.
  - The month resets on the 1st at 00:00 Asia/Dhaka.
  - Free talks are 5 minutes.
  - A talk counts once its socket opened, unless its debrief was `too_short` or `failed`.
  - The limit is checked only at talk start (422 `free-limit`). A running talk and its feedback always finish.
  - Practice stays free.
  - Home shows "4 of 7 free talks left in your first week" or "1 of 2 free talks left this month", and Me shows the plan.
- **Unlimited learners** (no counter, no limit):
  - the founder and staff: `scripts/unlimited.sh <email>`. Sign in once first; the script prints how many accounts changed.
  - the smoke test and live probes, which use the probes invite (`scripts/probe-invite.sh`, `invite.unlimited = true`).
  - The live-talk cap (`BOLO_TALK_MAX_LIVE`) still applies to everyone.
- **Known gap:** deleting everything and signing in again starts a new free week. Preventing that would mean keeping a one-way code of the Google account after deletion, which is a founder decision.

## Full chat

- **See full chat** (DBF-6, US-4.10) is in the debrief's card list, live and from History. It shows the whole talk as bubbles: Bolo on the left, the learner on the right.
- **`GET /api/talk/{id}/chat`** returns `{topic, turns[{speaker, text}], marks[{turn, start, end, fix, title}]}`.
  - Only the talk's owner gets it, and only once its feedback is ready; otherwise 404.
- **Marks:**
  - Each mark underlines the words a fix is about: a sound fix's word, or an upgrade's phrase.
  - Tapping a mark opens that fix card, where its clip plays.
  - New debriefs store each fix's learner `turn`. Older ones find their spot by searching the learner's turns for the words.
- **No audio in the chat:** the whole talk's audio is deleted once feedback is ready (privacy and disk).
- The text stays after "Delete recording" ("Feedback and words are still here").

## Home

- **Home is the prototype's dashboard** (DesktopHome) inside the app shell's Talk tab:
  - a greeting by the clock ("Good evening, Rafi") and "Ready when you are.";
  - **Bolo's line:** "Last time: <topic>. Tell me what happened next.", from the last ready talk. A fixed line when there's none. Bolo's real memory is still to be discussed;
  - the **Talk** disc (Space starts a talk) and "Free talk · 5 min";
  - **Next up**: Finish your feedback, Practise <sound> or Practise sounds;
  - **This week.**
- **This week** (`GET /api/home` → `week`, `home/domain/Streak.java`):
  - **Active day:** a completed loop (ready feedback seen) or a practice attempt, on Dhaka dates.
  - **Rest:** one missed day per Saturday-to-Friday week is forgiven. Today without activity is still open.
  - A second miss in a week ends the run, quietly: "Welcome back. Let's start a new run."
- **Sidebar cards:** "Free plan" (the counter; the free-week note once) and "Bolo on your phone". On phones they're hidden, and the counter shows under Talk.
- **Close feedback** and **Esc** return to Home. Esc also closes practice, the full chat and the delete sheet.

## Your voice, then and now

- **Day 1** is the learner's sign-up date (Asia/Dhaka). The intro comes back on **Day 7, 14 and 21, then every 30 days** (`learner/domain/IntroSchedule.java`).
- **When it's due:** Home's Next up offers it, after unseen feedback, for 7 days.
- **Endpoints:** `GET /api/me/voice`, `POST /api/me/intro/{day}` (multipart; `audio` only for accounts that keep recordings), `GET /api/me/intro/{day}`.
- **Where clips live:**
  - The audio stays in the browser (`intro-<learnerId>-<day>`) and goes to the server only for accounts that keep recordings.
  - Server copies go after 90 days (the retention sweep); the dates stay.
  - Sign-out and Delete everything clear this browser's intros.
- **On Progress:** Day 1 and the latest intro side by side, with one line: a skill that rose, or the effort since Day 1.

## Drills

- **Practise (3 min)** (debrief), **Practise these (3 min)** (History) and Home's practice card open up to 3 drills from that talk's fixes (`GET /api/talk/{id}/drills`, `coaching/domain/DrillPlan.java`):
  - a sound fix → minimal pairs: 3 listen rounds, then 5 words to say;
  - the first upgrade → say it better (3 rounds: read, key words hidden, from memory);
  - a second upgrade, or short answers → shadowing (hear, the mic opens, both back; Slower is 0.75×).
- **Pair decks:** `assessment/domain/MinimalPairs.java`, pending the teacher's review.
- **Coach audio:** `GET /api/talk/{id}/drills/say?text=` speaks only that talk's drill texts, at most 30 a minute. It's cached at `tts/coach/<sha256>.wav`.
- **Rules:**
  - 3 tries per item, then "Good effort. We'll come back to this one."
  - Skip and Close (Esc) queue drills in this browser (`bolo.drillQueue`); 3 skips retire one.
  - The end lists what moved, with one **Done**.
  - Attempts count toward the week's run.

## Admin portal and plans

- **https://bolo.eliooo.org/admin** is only for signed-in Google accounts listed in `BOLO_ADMIN_EMAILS` (`deploy/compose.prod.yml`); everyone else gets "Not found" (404 on `/api/admin/*`).
  - **Users:** search by email or name; plan, talks this month, last talk; an **Unlimited** switch; **Give <plan> for N days**, for friends.
  - **Usage:** per day, talks, minutes, new accounts and an **estimated** cost from the usage ledger (speech $1 per audio hour, voice $16 per million characters, Claude $3 / $15 per million tokens in / out). Also live talks now, and today against the daily cap.
  - **Settings:** the **daily talk cap** (default 300), and each plan's talks a month and prices in ৳ and $. No deploy needed.
- **Plans** (`plan_setting`, `subscription`; ACC-5):
  - Basic ৳300 / 30, Premium ৳500 / 50, Ultimate ৳1000 / 100 talks a month (the founder's numbers, 2026-11-12, migration V24; editable in Settings). A plan counts the Dhaka calendar month since it began; a new plan starts when the current one ends; when it ends, the free plan applies again.
  - Grants come from the admin now; referrals and bKash come next.
- **Daily cap:** when today's talks (Asia/Dhaka, unlimited learners excluded) reach the cap, a start is refused (`422 daily-cap`) and the learner sees "Bolo is resting… Back tomorrow." A running talk always finishes.

## Help, Terms and Refund policy

- **Report a problem:** the sidebar's "Need help?" card, or Me → Help, opens a dialog.
  - It sends `POST /api/help {message, context{view, talkId, browser}}`: no audio and no transcript, at most 5 an hour.
  - Reports land in **/admin → Help**, with **Done**.
- **/terms** (Terms of Use, 13+) and **/refund** (Refund policy: monthly, no automatic renewal while payments are manual; a full refund within 3 days if at most 1 talk used). Both are linked from the sign-in sheet, Me and /privacy.
- **Contact everywhere:** k.tanvir.hossain@gmail.com.
- **Trouble? Report a problem** also appears on the mic trouble screens in onboarding and on a talk that can't start (review P2b), so phone learners are never stuck.

## Pricing and waitlist

- **/pricing** works for anyone, even signed out.
  - It shows Free and then the plans from `GET /api/plans` (edit them in **/admin → Settings**). Basic is preselected.
  - Prices are in ৳ when the browser's time zone is Asia/Dhaka, otherwise in $. "In Bangladesh? / Not in Bangladesh?" switches the currency, and the choice is kept in this browser (`bolo.region`).
- **Payments aren't open yet,** so the main button joins a waitlist:
  - in ৳: "bKash payments open in a few days";
  - in $: "Card payments are coming soon".
  - A visitor without an account signs in with Google first. One choice per account; the latest wins.
- **/admin → Waitlist** shows counts per plan (৳ and $) and who is waiting, with their email and time zone. Email them when payments open.
- **Links to /pricing:** "See plans" on the out-of-talks sheet, on the sidebar's plan card, on Me's plan row and in the Terms.
- **Delete everything** removes the waitlist row.

## Invite friends

- **Me → Invite friends** (accounts only) shows "Invite 3 friends, get a month of Premium": 3 slots, the learner's link `/?ref=CODE`, **Copy** and **Share invite link**. The share sheet is used where there is one; otherwise the link is copied.
- **A friend counts** when a sign-in carrying the code **creates a new Google account** and that account then has a counted talk.
  - These never count: signing into an existing account, your own link, or a Google account that had talks before (deleted and made again).
- **The reward:** every 3 counted friends gives 30 days of Premium (`subscription.source = referral`), at most 3 times. It is granted the next time the learner opens Home or Invite.
  - Home says "A month of Premium is yours. Until …" once.
  - A month earned while already on Premium starts when the current one ends (same-plan grants extend; admin grants too).
- **The offer runs until `bolo.referral.until`** (default 2027-11-30, Dhaka date). After that no new friends are recorded and the sheet stops offering it; months already earned still arrive.
- **Tables:** `referral_code`, `referral`, `referral_reward`. All go with the learner on delete everything.

## bKash payments (manual, Option A)

- **Turn it on:** go to /admin → Settings → "bKash number for payments", type your personal bKash number (01XXXXXXXXX) and Save. **On since 2026-11-12: 01998356878.**
  - Empty means bKash is off, and ৳ pricing shows the waitlist instead.
  - The number is shown publicly on /pricing (`GET /api/payments/bkash`).
- **The learner's side:** /pricing in ৳ → "Pay with bKash · ৳300".
  - The sheet says: Send Money ৳{price} to your number, then type the TrxID and the number they paid from.
  - The payment becomes **pending**, and both /pricing and Me say "Payment being checked".
  - Rules: one pending at a time; a TrxID once, ever; 5 tries a day.
- **Your routine (daily, or when you get a bKash SMS):**
  1. Open /admin → **Payments**.
  2. For each pending row, find the TrxID in the bKash app (Statement). Check that the amount matches, **and that the sender number is the row's "Paid from" number.** A TrxID shows in the payer's SMS, so on a shared phone someone else could claim it.
  3. **Approve** gives the plan for 30 days from now. If they already have any plan, the new 30 days start when it ends (plans queue; they never run on top of each other).
  4. **Reject** (choose the reason first) shows the learner the reason.
  - A payment is decided once. A second click says so.
- **A real payment you reject** (wrong amount, or the plan wasn't available) must be **sent back**. Use bKash Send Money to the "Paid from" number within 7 days. Its TrxID stays used.
  - With "Amount doesn't match", the learner is told the money comes back within 7 days and asked to pay the exact amount again.
- **TrxIDs stay used for good,** even after "delete everything" (the `used_trx` table holds only the TrxID and a time). A pending payment deleted with its learner disappears from the list, so refund it from the bKash statement.
- **Refunds** (refund policy): send the money back by bKash to the "Paid from" number by hand. Nothing in Bolo changes automatically, so ask Claude to end the subscription early if needed.
- **Later (P2f):** an SMS forwarder on your Android phone will auto-match TrxID and amount.

## Talk view: the live chat (TLK-8, TLK-16 changed 2026-11-12)

- **Chat (the default)** shows the talk as a chat in the sky above the unchanged scene:
  - Bolo's turns are on the left, filling in sentence by sentence as it speaks. Repeat sits on its latest turn, and R replays that bubble.
  - The learner's words appear live in a dashed bubble on the right, then settle into the text saved for the debrief.
  - The chat follows the newest line unless the learner has scrolled up; **Latest** brings it back.
  - The top shows the time left ("3:42 left", then "1 minute left", then "Wrapping up"), from the server, and it stops while paused.
  - The dock shows a five-bar mic level meter.
  - C (or the CC button) hides or shows the chat.
- **Classic** (Me → Talk view) is the earlier screen: Bolo's caption only and the time arc. The setting is stored in `learner_settings.talk_view`.
- **New socket messages** (server → browser):
  - `you {turn, text}`: the learner's live words, at most every 200 ms, during their turn only, never stored;
  - `you_drop {turn}`: a live turn that isn't kept (unclear, paused, repeat asked);
  - `turn_end` now carries `text`;
  - `caption` carries `repeatOf` for an R repeat;
  - `state`, `paused` and `resumed` carry `leftMs`.

## What Bolo remembers (TLK-11 changed, TLK-17, ACC-9; 2026-11-13)

Bolo keeps one short note per learner (table `learner_memory`) and uses it to open each talk with a personal follow-up.

- **How the note is updated.** After a talk ends with at least 2 learner turns, one `claude-sonnet-5-5` call (`bolo.memory.model`) rewrites the note from the old note and the transcript. It runs off the talk's path, usually within about 15 seconds of the talk ending. It never runs for a talk that ended in crisis care, or for a learner with remembering off. If the call fails, the old note stays and the log says `memory update failed` (no learner words are logged).
- **Caps** (enforced in code): 12 About lines, 8 follow-ups, 8 interests, 6 recent topics, 120 characters a line. A follow-up drops 30 days after it was last mentioned.
- **The opener.** When a talk opens, the server picks one follow-up: a plan that's due, then a worry, then practice. That follow-up then rests for 2 talks and 3 days. Bolo also gets 3 ideas from the topic bank (`memory/domain/TopicBank.java`).
- **Test it by clicking** on bolo.eliooo.org:
  1. In a talk, mention a plan with a day ("I'm sending my CV to the bank on Thursday"), and talk for at least 2 turns.
  2. End the talk and wait about 15 seconds.
  3. Open Me → What Bolo remembers: the plan is under To follow up.
  4. Start the next talk. Bolo's first line asks about it.
  5. Remove the line (×), and the talk after that doesn't bring it up.
- **Privacy.** There is no admin view of anyone's note. Delete everything removes it (database cascade). Turning remembering off deletes the note.
- **Costs.** One Sonnet call per finished talk, on the `usage` table like the Coach's.

## Bolo's voice and mood (SET-5, SET-6; 2026-11-13)

The learner picks Bolo's voice and mood in Me → Speaking (on a phone, the rows "Bolo's voice" and "Bolo's mood"; on desktop, the pickers in place). Both apply from the next talk; a live talk keeps what it started with.

- **The voice map** is in `api/src/main/resources/application.yml` under `bolo.speech.azure.buddy-voices`. The key is accent-gender:
  - British: female Sonia (the default), male Ryan;
  - American: female Ava, male Guy;
  - Indian: female Neerja, male Prabhat.
  - To change a voice, edit the map and deploy. An unknown key falls back to Sonia.
  - Any voice equal to the Coach's (`en-US-AndrewNeural`) is dropped, so Bolo never sounds like the Coach.
  - Guy was picked for American male because it's the American voice least like Andrew.
- **Mood** is one style line in Bolo's instructions (`BuddyPrompt.moodStyle`): funny, professional or calm (friendly adds nothing). It never changes the voice or the speed.
- **Hear it.** `GET /api/voices/{key}/sample` synthesises "Hi, I'm Bolo. What would you like to talk about today?" once per voice, then serves it from memory until the next deploy. It's limited to 20 requests a minute per learner (429). The first play of each voice after a deploy costs one short Azure call.
- **Test it by clicking** on bolo.eliooo.org:
  1. Me → Speaking → Bolo's voice. Press Hear it on all 6 voices (switch Female/Male).
  2. Choose American · Male.
  3. Bolo's mood → Funny.
  4. Start a talk: Bolo speaks in the American male voice, playfully.
  5. Switch back to British · Female and Friendly.

## Time to answer and I stammer (AX-7 changed, AX-8; 2026-11-14)

Me → Speaking → **Time to answer** (Automatic, Quick, Normal, Relaxed) and **I stammer**. Both apply from the next talk.

- **The timings** are in `application.yml`: the normal speed is the flat `bolo.talk.*` keys (`quiet-encourage-ms`, `quiet-hint-ms`, `quiet-pause-ms`, `speculate-after-ms`, `end-after-ms`, `unfinished-end-after-ms`); quick and relaxed are under `bolo.talk.speeds.*`; the stammer floors are under `bolo.talk.stammer.*` (each value is at least the floor when I stammer is on).
- **Automatic.** Each learner turn saves `talk_turn.start_ms` (quiet time before they started, kept across a pause or replay). After every talk, the median of the last 30 picks the speed into `learner_settings.answer_time_auto` (under 3 s quick, up to 6 s normal, else relaxed; fewer than 5 answers changes nothing). A speed the learner chose (`answer_time`) is never changed.
- **I stammer** also makes the feedback leave out repeats and broken-off words from sound cards, ignores blocks in words per minute, and tells the Coach never to pick or fix repeats, blocks or pauses.
- **Test it by clicking:**
  1. Me → Speaking → Time to answer: it says "Automatic · Normal" for a new learner.
  2. Choose Relaxed, start a talk and stay quiet: Bolo waits about 30 s before helping.
  3. Choose Quick: Bolo helps after about 5 s and replies sooner when you stop.
  4. Turn I stammer on, start a talk, pause for 3 s mid-sentence: Bolo doesn't take the turn.
  5. Set it back to Automatic and I stammer off.

## Ratings (DBF-8; 2026-11-14)

"How was today?" shows after the feedback of a learner's 2nd, 3rd and 4th talks with feedback, then every third (7, 10, 13 …), never after the first, never twice for one talk, never from History.

- **Data:** `talk_rating` (one row per talk; `score` 1–5, or null when skipped; `note` up to 300 characters).
- **API:** `GET /api/talk/{id}/rating` → `{ask}`; `PUT /api/talk/{id}/rating` `{score, note}`. A skip never clears a saved score.
- **Admin → Ratings:** the 30-day average, the share of 4–5 (the PRD goal is at least 70%), the count, and the 20 newest notes.
- **Test it by clicking:** finish the feedback of your 2nd talk (go to the last card). The sheet asks "How was today?"; tap a face, write a note, Send. Then check Admin → Ratings.

## Reminders (PRG-5, PRG-6, PRG-7; 2026-11-14)

- **How it works.** Web Push. Every minute the API sends the reminders whose time has come (local time + 2 h window, once
  a local day, never on a day the learner started a talk or has no talk available). After 3 ignored in a row they stop;
  7 days later one "We're here whenever you're ready."; opening Bolo starts them again. The line comes from Bolo's notes
  (written after each talk that changes them), else a plain line; Keep it private → "Time for today's talk."
- **Keys.** `BOLO_VAPID_PUBLIC_KEY` / `BOLO_VAPID_PRIVATE_KEY` live only in `/opt/web-sites/bolo/bolo.env`, made on the server and
  never printed (copied once, server to server, in the move from EC2):
  ```
  cd /opt/web-sites/bolo && umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out /tmp/vapid.pem \
    && echo "BOLO_VAPID_PUBLIC_KEY=$(openssl ec -in /tmp/vapid.pem -pubout -outform DER 2>/dev/null | tail -c 65 | base64 | tr '+/' '-_' | tr -d '=\n')" >> bolo.env \
    && echo "BOLO_VAPID_PRIVATE_KEY=$(openssl pkcs8 -topk8 -nocrypt -in /tmp/vapid.pem -outform DER | base64 | tr -d '\n')" >> bolo.env \
    && rm /tmp/vapid.pem && grep -c BOLO_VAPID_ bolo.env
  ```
  Without them the API logs an error at start and sends nothing (talks keep working). A new key pair means every
  browser must turn reminders on again (old subscriptions answer 403/410 and are removed).
- **Test it.** Admin portal → **Send me a test reminder** (sends the next line now to your browsers). For the real path:
  Me → Daily reminder, a time 2 minutes ahead.
- **Read it.**
  ```
  select date(at at time zone 'Asia/Dhaka') d, count(*) filter (where name='reminder_sent') sent,
         count(*) filter (where name='reminder_opened') opened
  from event where name in ('reminder_sent','reminder_opened') group by 1 order by 1 desc limit 14;
  select props->>'hook_type' hook, count(*) from event where name='reminder_sent' group by 1;
  ```
- **Stop every reminder now.** `update reminder_settings set enabled = false;` (learners can turn theirs back on).

## Standup rehearsal (SCN-1, SCN-2; 2026-11-15)

- **What it is:** under the Talk button, **Change** picks Free talk or a Standup rehearsal (Friendly / Realistic). Saved
  on the learner (`learner_settings.scenario`, `difficulty`) and copied onto each talk (`talk_session.scenario`,
  `difficulty`); a change during a talk applies from the next one.
- **Cut-ins (Realistic only):** `bolo.talk.standup.*` in `application.yml` — after `cut-in-after-ms` (20 s) of speech in
  one turn, a breath of `cut-in-silence-ms` (0.4 s) ends the turn and Bolo asks one short follow-up; at most `cut-in-max`
  (2) a talk, `cut-in-gap-ms` (60 s) apart, never with under `cut-in-not-last-ms` (30 s) left, never in the first turn,
  after a pause or after a hint, never with I stammer on.
- **The tip:** a standup's debrief asks the Coach for one `standupTip` (outcome_first, give_a_date, blocker_and_ask); it
  takes the last card's place. A tip not quoted from the talk is dropped.
- **How many standups, how many cut-ins:**
  `select props->>'scenario' s, count(*) from event where name = 'session_started' and at > now() - interval '7 days' group by 1;`
  and `select count(*), count(distinct learner_id) from event where name = 'standup_interrupted' and at > now() - interval '7 days';`
- **Turn cut-ins off quickly:** set `BOLO_TALK_STANDUP_CUT_IN_MAX=0` in `bolo.env` and restart bolo-api.

## Bolo's hats and 10-minute talks (SCN-4, SCN-5; 2026-11-16)

- **Hats:** `learner_settings.scenario` / `talk_session.scenario` = `free | standup | teacher | ielts` (V33).
- **English teacher:** after each learner turn (from turn 2, 3 turns apart, at most 4 a talk) a small model call
  (`bolo.talk.teacher.model`, default `claude-haiku-5-5`, timeout `bolo.talk.teacher.timeout-ms`, default 2500) decides
  whether to teach. A slow or failed call means Bolo just replies. The retry is judged in Java (word order match ≥ 80 %
  nailed, ≥ 50 % closer, else good try). Socket messages `teach` and `judged`.
- **IELTS practice:** prompt only (examiner, never a band score); answering timers at least Relaxed.
- **Talk length:** `learner_settings.talk_minutes` (5 | 10). Premium and Ultimate (and learners with no plan) get their
  choice; free and Basic get 5. A 10-minute talk counts as one talk.
- **How often the teacher teaches:**
  `select name, props->>'result', count(*) from event where name in ('teacher_taught','teacher_judged') and at > now() - interval '7 days' group by 1, 2;`


## Founder feedback 2026-11-18: teacher, opener, Coach cards, Bangla

- **English teacher:** opens with "Is there anything you'd like to learn today?"; teaches grammar / a better word / a natural phrase / an idiom (`teach` socket message carries `kind`); gap 2 turns, at most 6 a talk (10 in 10 minutes). Model and timeout as before (`bolo.talk.teacher.model`, `bolo.talk.teacher.timeout-ms`).
- **Opener:** a free talk with history offers three things (last topic or follow-up, another from history, a curious question from `TopicBank.curious()`); fixed per talk id. Standup, IELTS and the teacher never use the memory opener.
- **Coach:** Grammar and Vocabulary cards (`kind` `grammar` / `vocabulary` in the debrief body); at most 5 cards.
- **Bangla:** a turn whose English confidence is under `bolo.talk.bangla.max-english-confidence` (0.85), has no score yet, or has speech but no words, is checked once by Azure language identification, English or Bangla (`AzureBanglaSpeech`, SDK, at most 60 s of audio). The check starts when the learner pauses (with the speculative reply); the end of the turn waits at most `bolo.talk.bangla.timeout-ms` (3500). Accepted as Bangla when Azure names bn-IN and the text is Bangla script with confidence ≥ `bolo.talk.bangla.min-bangla-confidence` (0.6). Every Bangla turn waits for the safety classifier before Bolo answers, and a failed classifier counts as a crisis. Cost: about one extra recognition of the turn for each checked turn (accented learners: many turns).
  - To switch it off without a deploy: add `BOLO_TALK_BANGLA_ENABLED=false` to `/opt/web-sites/bolo/bolo.env` and restart the API container (deploy.sh procedure). The thresholds can be set the same way (`BOLO_TALK_BANGLA_MAX_ENGLISH_CONFIDENCE`, `BOLO_TALK_BANGLA_MIN_BANGLA_CONFIDENCE`).
  - Logs never carry the recognised text; a failure logs `bangla recognition failed for talk <id>: <exception class>`.
