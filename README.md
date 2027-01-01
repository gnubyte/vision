> **Vision** — the harness for macOS and, from 0.20, iPhone and iPad, at
> [github.com/gnubyte/vision](https://github.com/gnubyte/vision). Each release attaches the Mac `Vision.dmg` and
> the iPhone `Vision.ipa`; the iPhone app also has a repository of its own,
> [gnubyte/vision-ios](https://github.com/gnubyte/vision-ios). (Mac releases 0.16–0.19 were published at
> [phastings503cm/vision-mac](https://github.com/phastings503cm/vision-mac).)

<p align="center">
  <img src="assets/logo/logo.png" alt="Vision for macOS" width="120" />
</p>

<h1 align="center">Vision for macOS</h1>

<p align="center">
  A native SwiftUI coding agent that <em>is</em> the harness. It runs the tool loop itself and talks
  straight to an OpenAI-compatible model server — a DGX Spark or Strix Halo on your LAN, a local
  Ollama or LM Studio, a GLM, Kimi, Qwen, DeepSeek, OpenAI, Fireworks AI or DigitalOcean plan — or Amazon Bedrock, and it can put several
  of them to work at once. No Node, no sidecar process, no web view.
</p>

<p align="center">
  <img src="assets/screenshot.png" alt="Vision in code mode: project tree, syntax-highlighted editor, integrated terminal, and the agent alongside" width="960" />
</p>
<p align="center">
  <em>Chat with the plan panel</em> · <a href="assets/screenshots/chat.png">full size</a> ·
  <a href="assets/screenshots/setup.png">the setup wizard</a> ·
  <a href="assets/screenshots/settings-models.png">Settings ▸ AI Models</a>
</p>

---

## What it is

Vision owns the agent loop end to end — there is no server process behind it:

```
you → VisionHarnessCore.Engine → OpenAI-compatible /chat/completions → tool calls → files & shell → you
```

The practical difference is that there is nothing to install alongside it and nothing to keep
running. Point it at a model and open a folder — or several: ⌘-select multiple folders in the open
panel (or **Add Folder to Session…**, ⌘⇧O) and the agent works across all of them; every folder's
instruction files load, and all of them are inside the permission boundary.

## Download

Grab the latest build from [Releases](https://github.com/gnubyte/vision/releases), or a build of the newest
commit from [Actions ▸ CI](https://github.com/gnubyte/vision/actions/workflows/ci.yml) (the latest run ▸
Artifacts ▸ `Vision-macOS-dmg`). The
`Vision.dmg` contains the app — drag **Vision** into **Applications**.

<!-- The README's one mention of the app's old name, so its users recognise it. Keep it to this sentence. -->
Vision was previously called DSH: its first launch brings over your chats, settings, keys and vault, and a
project's `.dsh` folder and `DSH.md` keep working.

> Releases are ad-hoc-signed, not notarized, for Apple Silicon (arm64), macOS 14+. macOS blocks the first
> launch. To open it:
>
> - **macOS 15 or later:** click **Done**. Open **System Settings ▸ Privacy & Security**, scroll down to
>   **Security**, click **Open Anyway** next to the line about Vision, and confirm.
> - **macOS 14:** right-click Vision in **Applications** and choose **Open**.
> - **Any version:** run this in Terminal, then open Vision as usual:
>
> ```bash
> xattr -d com.apple.quarantine /Applications/Vision.app
> ```
>
> Each release also attaches `Vision.ipa`, the iPhone and iPad app, unsigned: see
> [Vision for iPhone](#vision-for-iphone) for how to install it.

## Build

```bash
./bundle.sh release
open build/Vision.app
```

Every push also keeps a ready-made build: **Actions ▸ CI ▸ the latest run ▸ Artifacts ▸ `Vision-macOS-dmg`**.

Requires Swift 6 / Xcode 26 and macOS 14+. The iPhone app builds from the same sources — see
[Vision for iPhone](#vision-for-iphone).

Making a release (version bump, notes, tag, or doing it all by hand on a Mac): see [RELEASING.md](RELEASING.md).

## First run

The setup wizard runs on first launch and is re-runnable any time from **Settings ▸ Run Again…** or
**Help ▸ Run Setup Wizard…**. Eight steps: pick a backend, enter its address (and key, if your
server wants one), prove the connection works, choose a model, set the context window and default
thinking level, pin a permission preset, and optionally open a project. Re-running it edits the
existing route in place, so headers and other settings survive.

Three choices on the backend page start a guide instead: **My Spark Swapper (DGX Spark or Strix Halo)**
sets a Swapper box up from one connection code, **A subscription or API plan — GLM, Kimi, Qwen, OpenAI**
shows where to get a key and checks it, and **Amazon Bedrock with my AWS account (guided)** signs you in
to AWS. Each is described below, and each is also under **Add** in **Settings ▸ AI Models**.

### Context window

Leave it on **Auto**. Every turn the app re-reads `GET /v1/models` — vLLM and SGLang both report
`max_model_len` there (1,000,000 for the Spark's YaRN serve, 524,288 for Qwen3.8 Flash at 512K) — so
the gauge and auto-compaction always budget against what the server is actually serving. If the
configured model id isn't served but the server serves exactly one model (a box that swaps models),
the app follows it and says so in the chat. Pick a fixed size only to cap the window lower. `/context`
shows the figure and where it came from.

### Switching models

The **model menu** under the composer shows the model in use and its window, and switches in one click:

- **<box> — what it serves**, one section per [Spark Swapper](https://github.com/gnubyte/DGX-Spark-Swapper)
  box: its models with their context window and speed ("27 tok/s measured here", or the published
  figure). Picking one asks *that* box to stop the current server and load the other; a banner above the
  composer tracks the steps, sending is paused while it switches, and when it's done every route on that
  box follows the new model and window automatically (OpenClaw is repointed by the swapper). Models the
  box knows but hasn't downloaded are listed as *Not installed* — install them from **Settings ▸ Model
  Servers**. `/swap` lists every box's models; `/swap flash` switches the box behind the primary (or the
  only box); `/swap evo flash` names the box by the start of its name.
- **Primary · Subagents · Backups · Other models**: every route that's switched on in **Settings ▸ AI
  Models**, each marked private (a lock) or masked (a shield). Picking one makes it the primary.
  **Subagents** at the bottom says where they run and has a checkbox per model, the primary included.

### Thinking

For reasoning models, the composer's **Thinking** menu (or `/think <level>`) sets how hard the model
thinks in that chat: Off · Low · Medium · High · Max, over a per-provider default set in the wizard or
Settings. On a self-hosted server it is sent as `chat_template_kwargs.enable_thinking` plus
`reasoning_effort` (top-level and in the template kwargs); hosted APIs get only `reasoning_effort`.
Templates disagree on vocabulary — Qwen3.8 accepts `low`/`medium`/`xhigh` and 400s on `high` — so
when a server rejects a word the client picks the nearest one it lists, retries once, and remembers
it. The model's reasoning streams live under the "Thinking…" row.

### Connecting a Spark Swapper

[Spark Swapper](https://github.com/gnubyte/DGX-Spark-Swapper) is the web control panel on a DGX Spark —
and, from Swapper 2.0, on an AMD Strix Halo box — that switches which model the box serves. Open its web
page, choose **Connect ▸ Connect Vision** and copy the connection code (`SSC1:…`). Then choose **My Spark
Swapper (DGX Spark or Strix Halo)** in the wizard, or **Add ▸ Spark Swapper (connection code)…** in
**Settings ▸ AI Models**:

1. **Paste the code.** It carries the box's name and addresses, its certificate's fingerprint, and an app
   token made for Vision — revoke it on the Swapper's Connect tab any time.
2. **Check it.** Vision goes on only if the box shows exactly the certificate the code names (a certificate
   your Mac trusts isn't enough), then reads what the box serves.
3. **Pick the model.** The box's models with context and speed, the one serving now preselected. Switch
   to another there and then — or install one the box hasn't downloaded yet (its size and how long it
   takes are shown) and **Switch to It** when it's done.
4. **How should Vision use it?** Primary, subagent or backup (see below) — and private, since it's your own
   hardware.
5. **Save and say hello.** The route is saved with the certificate pinned (the box's model server shows
   the same certificate), its key and the app token in your Keychain, and a first message goes through it.

**Settings ▸ Model Servers** lists every box: whether it's online, what it serves and its context, its
Swapper version and its models — installed or not, with **Install on <box>** — plus **Open Its Web
Page**, **Rename…** and **Remove**. With Swapper 2.2 a box's row also shows its memory, a **Context window**
menu on models that can be served with more than one (Qwen3.8 Flash Next: 256K or 512K — it asks first, since a
serving model restarts), a **Pictures** switch for Qwen-Image next to the model with what's in the way when a
picture can't be made, and the box's **Recent activity**. From Swapper 2.1.2, **Add a model from Hugging Face**
checks a link first — what the model is, how big, whether this box can run it — and then adds it and follows
its install (the connection must belong to an admin of the box). A box that stops answering says since when and offers
**Try Again**; one that drops off the network in the middle of a switch no longer holds every chat's Send
hostage. A Swapper older than 2.0 (no Connect tab) connects there with
**Connect with an address and login instead** (the guide has the same link); its password goes to the
Keychain. A Spark set up in Settings ▸ Spark before 0.14 is carried over as the first box.

### Subscription plans: GLM, Kimi, Qwen, DeepSeek, OpenAI, Fireworks AI, DigitalOcean

Choose **A subscription or API plan — GLM, Kimi, Qwen, DeepSeek, OpenAI** in the wizard, or **Add ▸ Subscription
plan…** in **Settings ▸ AI Models**. The guide knows these plans, each with its International and China
addresses where it has both (the wizard's choice also names Fireworks AI and DigitalOcean):

| Plan | Models |
|---|---|
| Z.ai — GLM Coding Plan | `glm-5.4` (1M context), `glm-5.3`, `glm-5.3-flash` |
| Z.ai — pay-as-you-go API | `glm-5.4`, `glm-5.3`, `glm-5.3-flash` |
| Kimi Code (subscription) | `k3.1-pro` (K3.1 Pro, up to 1M), `k3.1-pro-highspeed`, `kimi-for-coding` (K2.8), `kimi-for-coding-highspeed` |
| Moonshot (Kimi) — pay-as-you-go API | what `/models` lists; `kimi-k3.1-pro` recommended, then `kimi-k3.1-pro-highspeed`, `kimi-k3` |
| DeepSeek — pay-as-you-go API | what `/models` lists; `deepseek-v4-pro` recommended, then `deepseek-flash` (both 1M) |
| OpenAI API | what `/models` lists, the newest `gpt-*` chat model recommended |
| Qwen — Alibaba Cloud Coding Plan | `qwen3.7-plus`, `qwen3.6-plus`, `qwen3.5-plus`, `kimi-k2.5`, `glm-5`, `MiniMax-M2.5` |
| Qwen — Alibaba Cloud Token Plan | `qwen4-max`, `qwen3.8-max`, `qwen3.8-flash`, `qwen3.7-plus`, `glm-5.4`, `deepseek-v4-pro` |
| Qwen — Model Studio pay-as-you-go | what `/models` lists |
| Fireworks AI — pay-as-you-go API | what `/models` lists; `accounts/fireworks/models/glm-5p3` recommended, then `kimi-k3p1-pro`, `kimi-k3`, `deepseek-v4p1-flash-1214`, `glm-5p3-flash`, `minimax-m3p1-flash`, `minimax-m3`, `qwen4-max` |
| DigitalOcean — Gradient AI serverless inference | what `/models` lists; `glm-5.3` recommended, then `kimi-k3`, `deepseek-v4.1-flash`, `qwen3.8-max`, `openai-gpt-oss-120b` |

It walks you through getting a key for that plan (with a button to the right page, and the plan's
terms), takes the key — it goes to your Keychain — and catches recognisable mistakes, checks it
(`/models`, or a one-token message where a plan doesn't list models) with errors in plain words, lets you
pick the model, asks how Vision should use it, and says hello through it.

- **GLM-5.4 and GLM-5.3 always think.** Vision never asks them not to; the thinking menu maps to their `low` /
  `high` / `max`, and on Z.ai's own API it also asks Z.ai to keep the earlier reasoning in play.
- **The GLM Coding Plan names the tools it may be used in**, and Vision isn't one of them: Z.ai may restrict the
  plan's benefits when it's used here. The guide says so; the Z.ai pay-as-you-go API works with any app.
- **Kimi Code checks which app is calling.** Vision tells it honestly that it is Vision
  (`User-Agent: Vision/<version> (macOS)`) and never imitates another tool. If Kimi turns it away, Vision
  says so and suggests the Moonshot API, which works with any app. K3.1 Pro always thinks and sets its own
  temperature, so Vision sends only how hard (`low` / `high` / `max`).
- **DeepSeek sells no subscription or coding plan.** Its pay-as-you-go API (`https://api.deepseek.com`, keys from
  [platform.deepseek.com ▸ API Keys](https://platform.deepseek.com/api_keys)) is the official way in, and costs
  half off-peak — outside 01:00–04:00 and 06:00–10:00 UTC on weekdays, and all weekend. Thinking Off turns
  DeepSeek's thinking off; the other levels map to its `low` / `high` / `max`.
- **Reasoning goes back where it's asked for.** DeepSeek, Kimi, Moonshot, Z.ai and Fireworks want each turn's
  reasoning sent back with the turns that follow (DeepSeek refuses a tool call without it), so Vision keeps it with
  the turn and returns it. It shows under **Thinking…** as it streams, as with every other model.
- **The Qwen Coding Plan and Token Plan are for interactive use only** under Alibaba's terms, so their routes are
  marked *Interactive use only*: the Task Queue and `/goal` won't run while one is the primary. Both plans' keys
  start with `sk-sp-` but work only on their own plan's address.
- A ChatGPT Plus or Pro subscription doesn't include API access; the OpenAI API is billed separately.
- **Fireworks AI** (`https://api.fireworks.ai/inference/v1`) takes a key from
  [app.fireworks.ai ▸ API Keys](https://app.fireworks.ai/settings/users/api-keys); its model ids are full
  paths like `accounts/fireworks/models/glm-5p3`, and its thinking tops out at `high`. A Fire Pass key (`fpk_…`)
  works only on Fire Pass's own route, and the guide says so. **DigitalOcean** (`https://inference.do-ai.run/v1`) takes a
  *model access key* from the control panel's **Serverless Inference ▸ Model Access Keys**; a key limited to some
  models lists only those. Both are billed per token, both offer whatever `/models` serves today (embedding,
  speech and image models left out) with the models above first, and the context gauge knows their windows.
- Every plan is an online service, so its route starts out **not private** (see below).

### Pointing it at a DGX Spark

Following the [DGX Spark AI setup guide](https://github.com/phastings503cm/dgx-spark-wizard), the box
serves an OpenAI-compatible API over your LAN. In the wizard choose **DGX Spark or another server on
your network** and give it the host and port:

| Field | Value |
|---|---|
| Address | the Spark's hostname or LAN IP (`spark.local`, `192.168.1.50`, …) |
| Port | `8002` for the guide's serving stack |
| URL | built for you as `http://<address>:<port>/v1` |

**Test Connection** calls `GET /v1/models`. If it succeeds the model list populates the next step; if
it fails you get the actual error plus the thing that is usually wrong — a server bound to `127.0.0.1`
instead of `0.0.0.0` is invisible from another machine.

The same step handles Ollama (`127.0.0.1:11434`), LM Studio (`127.0.0.1:1234`), OpenAI, and
OpenRouter. API keys go to your login keychain, never into the preferences file.

An agent needs a model that can call tools. Qwen3, Qwen2.5-Coder, and DeepSeek-V3-class models work;
very small models will flail.

### Several models: primary, subagents, backups

**Settings ▸ AI Models** has a row for every model you've added, with switches for what it does:

| Switch | Meaning |
|---|---|
| **On** | Vision may use it. Switched off, it stays in the list but is never used. |
| **Primary** | Answers you — the conductor. Exactly one. |
| **Subagent** | Allows subagents here: this model takes side tasks from the primary, in parallel (the `agent`, `delegate` and background agents). Tick it for the primary too, and they run on its own provider next to the chat. Under a ticked row: how many at a time, and which model they use. |
| **Backup** | Takes over a turn when the primary doesn't answer. |
| **Private** | May see sensitive data; the others get it masked (next section). |

**Add** offers a Spark Swapper (connection code), a subscription plan, Amazon Bedrock, or any other
OpenAI-compatible server; **Test All** asks every model whether it answers and shows the result on its
row. **Duplicate** (the copy button on a row, or right-click) copies a model's whole setup — address,
headers, model, context window, thinking, privacy, certificate and API key — into a new row named
“<name> copy” just below it, and opens it in the editor, so another model on the same account is one field
away. The copy is switched on with no role; the original keeps its key, its roles and its place, and each
has its own Keychain item, so removing one never takes the other's key.

The model menu in the toolbar, under the composer, and on an Active Agents row selects a route **for that chat only**.
The user's route nickname is the primary label; the configured or live server model id is secondary detail. Two models
on one provider remain separate choices, with separate context-window probes. A running turn finishes on its current
route and the new choice applies to its next turn. Settings ▸ AI Models ▸ **Make Primary** changes the default for chats
without their own selection. Per-chat choices survive relaunch and fall back to the primary if their route is removed
or disabled.

- **Subagents** run on every model you allow them on. The primary counts: until you choose, it allows them
  and the others don't, so a single model can already work on several parts of a job at once, next to the
  chat. With other models ticked, side tasks go there first, least busy first, while the primary carries on;
  when those are all busy, subagents may use the primary too (a checkbox in the card at the top turns that
  off). A server that stops answering is skipped for a minute and its task moves to another one (told, if the
  task had already changed things, to look before repeating a step). With a single server, a subagent waits
  out an outage as long as the main agent does.
- **How many at a time** is set per model: 4 on the primary and 2 on the others unless you say otherwise, up
  to 16. Choose 1 for a server that works on one request at a time (Ollama or llama.cpp with a single slot):
  more would only wait in line there. When only one can work at a time in all, the chat is told that handing out
  several is no faster, so it keeps them for a long search or a review. On a plan or a service that bills by
  use, more at once uses it up faster; the card says so.
- **Another model for subagents**, under the same address and key: a cheaper or faster one of a hosted
  service, or a second one your own server serves. Its context window and output limit are what the server
  says of it, not what you set for the route. A server of yours that serves a single model keeps using that
  one.
- **Off.** Untick it for every model and the chat does everything itself: it isn't offered the subagent tools
  or told about them. The card at the top, the model menu and `/agents` say so, with how to turn them on. The
  same goes for unattended work (the queue, `/goal`) when the only models that allow them are for interactive
  use only.
- **They stay out of each other's way.** An agent says which files it will change, and a file one agent is
  changing is refused to the others until it is done, in every chat working in that folder. While others are at
  work there, a subagent can't run git commands that move the whole folder (switching branches, `git stash`,
  `git reset`), and the chat's own agent can't run the ones that throw work away. `delegate` runs tasks that
  name the same file, or that wait for another's result, one after the other. The report lists what each one
  changed, and what it was refused.
- **They keep to what the provider takes.** When a service says to slow down, it gets no new subagent until it
  has rested, then half as many as before and one more for each that finishes or minute that passes quietly. The
  chat's own requests go before its subagents', and a free place goes to the chat that has the fewest at work.
- **A new primary** keeps the previous one working as a subagent server when a fleet is running, so two
  Sparks and Bedrock are still three servers afterwards, in different roles. One you turned subagents off for
  stays off them, whoever leads.
- **Backups.** If the primary fails before it has said anything — unreachable, timed out, key refused,
  model gone, rate-limited, a server error — the same request goes to each backup in order, and the chat
  says so: "Spark didn't answer (the server refused the connection), so this turn ran on Kimi Code." For
  the next minute the primary is tried last — ten minutes after a timeout (a server that takes the request
  and says nothing costs the whole wait each time), or as long as a rate limit asked — and every chat on that
  primary shares what one learned. If every backup fails too, the primary's error stands and the
  usual retries take over. A reply that has started is never switched mid-way, and subagents don't use
  backups — the fleet already moves their tasks.
- One self-hosted machine counts as one subagent server however many of its models are listed (a Spark
  serves one model at a time), and editing a route never makes it the primary.
- Each subagent server is asked which model it is serving *right now*, so a Spark that swapped models is
  still used correctly. A hosted service such as Bedrock serves every model at once, so a cheaper Bedrock
  model can take the side tasks while a stronger one leads.
- The bar above the composer shows where the running subagents are ("Spark 2 ×2 · Amazon Bedrock").
  (With a single server, which isn't named, it says how many are at work and how many still wait.)
  A count is printed only when two or more subagents share a server, so a lone Bedrock agent is just
  "Amazon Bedrock". Expanded, the bar shows what each is doing; `/agents` lists the servers with how busy each is,
  whether it takes subagents, and until when it rests after being asked to slow down.

### Private models and the sensitive-data shield

A model is **private** when it runs on hardware you control. Vision decides by its address — `localhost`, a
loopback, LAN, link-local or Tailscale (100.64/10) address, a one-word host name, or a name ending in
`.local`, `.lan`, `.home`, `.home.arpa`, `.internal` or `.ts.net` — and everything else, Amazon Bedrock
and every plan included, starts out *not private*. Flip the **Private** switch either way; your choice
wins.

Before a request goes to a model that isn't private, Vision masks what's sensitive in it — in the system
prompt, the messages, tool results, earlier tool calls and attached text files. Each value becomes a
placeholder such as `⟦EMAIL_1⟧` or `⟦SECRET_1⟧` (the same value always gets the same one), and once a value
has been found it is masked wherever it appears, even without the `password:` that gave it away. The model
is told to use the placeholders as written, and the real values are put back on your Mac as the answer
streams in — in its text, its reasoning and its tool calls. Your chats, files and tools only ever see the
real values, and no mapping is stored. A shield under the reply says what was masked: "Masked 2 emails and
1 key before sending to Kimi Code".

The **Sensitive data** section of **Settings ▸ AI Models** chooses what counts: secrets and keys (private
keys, cloud and API tokens, passwords in URLs and settings), email addresses, phone numbers, ID and card
numbers (card numbers and IBANs only when their check digits add up), IP addresses (off by default), and
your own **custom terms** — client or patient names, project code names, one per line, `re:` for a
regular expression; they are kept in your Keychain, not the settings file. A type (`"password": "string"`) or a
reference to another variable (`$DB_PASSWORD`, `%TOKEN%`) isn't taken for a secret. Secrets in the Credentials
Vault are always masked. **Try it** shows exactly what a
model that isn't private would receive. Pictures and files that aren't plain text (a PDF, say) can't be
checked; the chat says so the first time it sends one to a model that isn't private.

When other models take subagents, the primary is told which places are private and to describe tasks for the
others in general terms. A task marked `sensitive` runs only on a private server; if none can take it, the
model is told to do it itself.

### Using Amazon Bedrock

On the wizard's backend page choose **Amazon Bedrock with my AWS account (guided)** — or **Settings ▸
AI Models ▸ Add ▸ Amazon Bedrock…** — for a guide written for people who have never used the AWS CLI. All it
needs is an AWS account you can sign in to on the website.

1. **The AWS CLI.** Vision looks for it (on your `PATH` and in `/usr/local/bin`, `/opt/homebrew/bin`,
   `~/.local/bin`, `~/aws-cli`) and installs it if it's missing or too old for the browser sign-in (2.32
   or later): Amazon's official installer package, downloaded from `awscli.amazonaws.com`, its signature
   checked with `pkgutil` (a Developer ID installer certificate from Amazon's Apple team, `94KV3E626L`),
   installed for you alone under `~/aws-cli` — no administrator prompt — with `aws` linked from
   `~/.local/bin`. If that's blocked it can install for everyone (macOS asks for your password) or with
   Homebrew.
2. **Sign in.** Pick a Region, then **Sign in with AWS**: Vision runs `aws login` into its own profile,
   `vision-bedrock`, so profiles you already have are left alone. Your browser opens the AWS sign-in page;
   Vision never sees your password. Already set up with IAM Identity Center (SSO), keys or a role? Choose
   **an AWS CLI profile I already have** — Vision runs `aws sso login` for SSO profiles.
3. **Pick a model.** The Region's chat models (Claude, Amazon Nova, Llama, Mistral, DeepSeek, …), the best
   of each family first, using a cross-Region inference profile where the model needs one. Search by
   name, switch Region without leaving the page, and see at a glance which models are ready to use.
4. **Enable it** — only when needed; most models are ready immediately:
   - **Claude** needs Anthropic's one-time *use case* form per AWS account. Vision asks the same questions
     (company, website, industry, who will use it, what for) and submits it.
   - **Marketplace models** show their offer first — price per unit, licence (EULA) link, refund policy —
     and are enabled only after you tick *I accept* and press **Accept and enable**.
   - Then Vision waits for AWS to finish (usually seconds, up to 15 minutes for a new subscription). If your
     AWS identity isn't allowed to do something, the page says which permission is missing and has a
     ready-made IAM policy to copy for your administrator.
5. **Connect** — saves the route (profile, Region, model), says hello through Bedrock, and asks whether
   the model should lead (main model) or take subagent tasks.

Requests are signed with SigV4 using short-lived credentials the AWS CLI exports for the profile
(`aws configure export-credentials`), refreshed before they expire; nothing secret is stored in Vision's
settings. Chats use Bedrock's Converse API with streaming, tools, images, prompt caching for Claude and
Nova, and Claude's extended thinking. When the sign-in runs out, the banner offers **Sign in to AWS…**;
**Settings ▸ AI Models** has **Sign in** and **Change…** (another model, Region or account) for each Bedrock
route, and the model menu has **Choose a Bedrock Model…**.

Costs are billed by AWS to your account (Amazon Bedrock, and AWS Marketplace for Marketplace models).
To remove Vision's sign-in: `aws logout --profile vision-bedrock`.

## Wanda: talk to your Mac

**Wanda** is Vision's voice-first computer-control mode, inspired by the Spotlight interaction and safety model of
[Valen-Team/open-skydive](https://github.com/Valen-Team/open-skydive). It is implemented natively in Vision — no
Electron app, Node sidecar, second model configuration, or background capture service. Choose **Wanda** in the mode
picker or press **⌘5**.

1. Configure one or more tool-capable chat models as usual. On first use Wanda probes only your existing private
   local/LAN routes, then pins its own best ready route — Qwen4 35B-A3B, including a local Atomic Chat Qwen4, is the
   strongest preference, and a loopback copy wins over LAN for the same model. It never changes your ordinary chats'
   routes, switches a model server, installs a model, or falls back to cloud through this recommender. The pinned
   route follows a later server-side model swap and uses its reported context window; failover stays on private routes.
   A Guardian chat-only route cannot drive this Mac.
2. Allow **Screen Recording**, **Accessibility**, and **Microphone** when macOS asks. Apple dictation also needs
   **Speech Recognition**. For an entirely local voice loop, open **Settings ▸ General ▸ Voice** and set up **Pocket
   TTS** plus **tinyASR** with **Prepare Local Voice**. Pocket streams low-latency English neural speech and includes
   Vision's original **Butler** assistant preset (not an imitation of Paul Bettany or Jarvis). **KittenTTS** remains a
   lightweight fallback; **NeuTTS Mini 1** is optional/multilingual and its account-gated model needs terms acceptance
   and a Hugging Face READ token once. Setup puts pinned runtimes/models under Application Support; inference is
   offline and voice cloning is disabled. Existing Kitten + tinyASR selections made by the previous automatic setup
   upgrade to Pocket once; a later deliberate voice change is respected.
3. Choose **Start Talking** (or **⇧⌘S** in Wanda). With tinyASR and Pocket/Kitten selected, the microphone stays open
   while the model works and Wanda speaks. Neural end-of-turn needs sustained audio quiet; fallback checkpoints wait
   longer so small noises do not cut off a request. Each new utterance starts with fresh acoustic state. Just start
   talking to interrupt speech or computer work. Wanda keeps the full answer in text but speaks a bounded, coherent
   summary (up to four sentences), plus occasional budgeted progress updates for significant tools. Apple/System
   voices use a safe half-duplex loop. Turn **Speak replies** or progress updates off for a quieter loop, or type instead.

**Wake phrases** are configurable in **Settings ▸ General ▸ Voice ▸ Wanda conversation** (defaults include “hey Wanda”
and “Jarvis”). Require one before every request, or leave phrases optional and simply strip them when recognized.
**Stop Wanda** always interrupts. **Mute Mic** (default **⌃⌥M**) drops audio before either recognizer without stopping
Wanda's work or unloading the warm local voice models; unmute starts a fresh utterance. **Hold to Talk** (default
**⌥Space**) listens while held and checkpoints on release. Both shortcuts can be recorded in Settings, with existing
menu commands protected from conflicts, and an on-screen hold button provides the same press/release behavior.

A floating, nonactivating **Wanda Status** panel stays above other apps and full-screen workspaces. It distinguishes
listening, speaking, model work, and actual computer control, names the current tool/action, and provides **Open
Vision**, **Interrupt**, and **Stop Listening** controls as appropriate. **Esc** interrupts the current action and
clears any queued replacement without losing hands-free mode; **Stop** (or **⌘.**) stops work, speech and listening.
Leaving Wanda stops the microphone and spoken reply and cancels pending screen/control work: there is no hidden
recording, watching or clicking. Full-duplex local speech failures stay quiet and keep listening rather than routing
an uncancelled system voice back into the microphone.

**Echo safety uses the actual playback signal.** Each local WAV registers a time-aligned acoustic reference when its
player starts. Microphone frames are compared across timing, gain and room-distortion tolerances on the serial ASR
queue; confirmed echo becomes equal-duration silence (never a time-compressing dropped frame), while sustained
independent speech still barges in. The utterance decision is latched before each PCM push, natural playback completion
flushes only that echo session, and recent text plus a bounded fuzzy match covers small residual ASR mistakes. Synthesis
time is not treated as audible playback, and no audio or transcript is logged for this processing.

**Wanda in a Code chat.** The phone button beside the composer's microphone starts a call in the current project chat,
not Wanda's separate session. Voice turns use the same chat history, project folder, model route, permission policy and
tools as typed prompts; running turns accept steering exactly like composer messages. The call speaks concise replies
and budgeted tool progress, with barge-in, **Mute Mic**, and **End Call**. Switching chats or modes, Stop All, or quitting
ends the call and releases its microphone and playback.

### Wanda's three control levels

| Level | What Wanda may do |
|---|---|
| **Auto-run** | Full access: act without approval prompts, including screen observation, computer control, writes and commands. |
| **Confirm Each Step** | Ask before every observation, control action or change. Read-only file and web lookups do not need a prompt. |
| **Guide Only** | Look and explain, with observation approved first. Control, writes, shell commands and unknown mutation tools are refused. |

Auto-run deliberately matches the ordinary harness's **Full access** behavior. Restricted modes keep independent
confirmation rules: exact command detail for shell/background processes, individual review of sensitive actions, and
hidden free-form sensitive keyboard text. Unknown tools fail closed in Guide Only and require approval in Confirm Each
Step. Screen text is treated as untrusted content, not instructions.

Wanda can use the native screenshots, window lists, accessibility trees, mouse, keyboard and app focus tools, plus
`open_application` and `open_url` for routine launching without a shell. It acts one step at a time and checks the
result before claiming success. With a text-only model it uses accessibility/text fallbacks and does not pretend to
have seen a screenshot.

### Voice, model and context limits

- **Speech is not sent to the chat model as audio.** Apple or tinyASR turns it into text, the existing streaming
  chat provider answers, and Pocket, KittenTTS, NeuTTS, System or ElevenLabs speech reads the answer. Thus Wanda works
  with ordinary streaming chat models rather than requiring a separate realtime-audio provider. Cloud routes receive task
  context and screenshots;
  Wanda labels those routes and warns that pictures cannot be scanned for secrets. Text is masked by the same shield
  as other chats.
- **Local-server limits apply.** The route's request-slot limit queues Wanda just like a chat. Its vision setting and
  learned image limit control whether screenshots are sent and how many fit in one request. Older tool images roll
  off first; a server that rejects an image teaches the route a lower limit for later turns.
- **Auto-compaction is always on.** Wanda resolves the model's real context window and compacts older conversation at
  75%, including between steps of a long turn. The newest context and the user's actual request are preserved by the
  shared compaction planner. The meter shows the current budget and the mode displays a compaction marker.
- **The conversation survives relaunch.** Wanda writes an image-free transcript under its own app-support folder;
  stale screenshots are deliberately not persisted. **Clear Conversation** in the gear menu starts fresh and revokes
  the session's observation/control approvals.

The interaction ideas come from Open Skydive; the engine, speech loop, tools, providers and safety implementation are
Vision's own Swift code. Open Skydive remains a separate Apache-2.0 project and is not required or bundled.

## Tools

The tool set matches [Qwen Code](https://qwenlm.github.io/qwen-code-docs/en/developers/tools/introduction/)
name for name, so prompts, skills, and habits from that ecosystem carry over:

| Tool | What it does |
|---|---|
| `read_file` | read a text file, with line numbers |
| `read_many_files` | read a batch in one call |
| `write_file` | create or replace a file |
| `edit` | replace an exact string inside a file |
| `list_directory` | list one directory |
| `glob` | find files by pattern (`**/*.swift`) |
| `grep` | search file contents |
| `run_shell_command` | run a command in the project folder |
| `web_fetch` | fetch a URL as text |
| `todo_write` | write the plan of a long job, then tick, start or drop its steps by number (`{"done":[2],"current":3}`); the chat shows each tick |
| `exit_plan_mode` | hand back a plan instead of doing the work |
| `agent` | a subagent for a scoped task, offered while some model allows subagents; `files` names what it will change, so no other agent touches it meanwhile; `agent_type` picks the kind (`general`, `explore`, `plan`, `review`, `worker`, or your own agent file), `run_in_background` keeps it working while you carry on, `sensitive` keeps it on a private server |
| `delegate` | hand out a list of tasks and get every report back together, side by side as far as they go: tasks that name the same `files`, or come `after` another, wait their turn; with several model servers they run on different machines |
| `save_memory` / `read_memory` | the harness's own persistent memory (about the user, people, projects) — stored with the app, never in the code folder |
| `list_chats` / `read_chat` | peer into the other conversations: what they discussed, decisions, paths |
| `use_skill` | load one of your skills when the task matches it |
| `elevenlabs_speech` | with an ElevenLabs key saved: text to an `.mp3` in the project, in your chosen voice or one named in the call (see [Integrations](#integrations)) |
| `meshy_generate_3d` | with a Meshy key saved: a 3D model from a prompt or a picture, saved in the project as `.glb` (or `.fbx`, `.obj`, `.usdz`, `.stl`, `.3mf`). Costs Meshy credits, so it asks first unless the chat has full access |
| `model_server` | with a Spark Swapper box connected: what each box serves, its models, memory and speed; switch models, change the context window, turn pictures on or off, install a model, look a Hugging Face model up or add it, read the box's activity. Anything that changes a box asks first (unless the chat has full access), never runs in plan mode, and is the main agent's alone |

**Models without function calling still work.** Many Qwen-class models on Ollama or older vLLM emit
tool calls inside plain text instead of `tool_calls`. When a turn finishes with no native calls, the
text is run through a parser that understands the `<function=…>` and `<tool_name>…` XML conventions,
the `<tool_call>{"name": …, "arguments": …}</tool_call>` form Qwen's chat models write, and a bare JSON
call that names a known tool. Values written as text are typed by the tool's schema, anything inside
`<think>` is ignored, and the recovered calls execute normally.

### Sturdier tools

- **Nearly-JSON arguments are fixed, not dropped.** A tool call whose arguments come wrapped in a ```json fence
  or a sentence, with a trailing comma, Python's `True`/`None`, a raw line break inside a string, a regex
  backslash such as `\d`, or the whole object sent as a string, is repaired before it runs (and in the
  transcript). Arguments that still aren't a JSON object get a clear error, and the tool doesn't run with none.
- **Stop stops the command.** Stopping a turn (or the tool watchdog firing) kills the shell command that is
  running instead of waiting out its timeout; a command's own `timeout` (up to 600s) is honoured.
- **No pagers, no prompts.** One-shot commands run with `PAGER=cat`, `GIT_PAGER=cat` and
  `GIT_TERMINAL_PROMPT=0` (your own values win), so `git log` and `git diff` return instead of sitting in `less`.
  Their output reaches the model without colour codes and redrawn progress bars.
- **Long results keep both ends**, with the gap marked — never the tail alone.
- **Searches skip dependency folders** (`node_modules`, `Pods`, `DerivedData`, `target`, `dist`, virtualenvs…),
  walk in a stable order, say when they stopped early, and `grep` reports the right line in CRLF files and files
  with emoji. A bare `glob` pattern (`*.json`) finds files at any depth.
- **`edit` doesn't guess.** A wrong path is an error, not a new file; a block that isn't found says why when it
  can (line-number prefixes copied from `read_file`, or the same lines with different indentation — and where).
- **Numbers and booleans written as text** (`"120"`, `"true"`) are read, as XML-style tool calls send them.
- **A call cut off by the output limit runs nothing** and tells the model to send a smaller one; the same
  failing call a third time in a row is told to change course.
- **A file that changed since the agent read it isn't overwritten.** `write_file` refuses until the file is
  read again (you saved it in the editor, another chat's agent edited it, a formatter ran); an `edit` still
  applies — it only touches text that matches now — and says the rest of the file has moved on.
- **A blank reply mid-task isn't the end.** A model that has been working with tools and sends back nothing
  is asked (twice at most) to carry on or to say what it did.
- **Compaction keeps up with the real window.** The size estimate is corrected by the prompt size the server
  reports, and an overflow error that names no limit (llama.cpp, `context_length_exceeded`) compacts and
  retries instead of ending the run. A long turn keeps compacting for as long as each compaction makes room
  (back under the trigger, or a tenth of the window freed; it stops after two in a row that don't), and on a
  small window one tool result keeps at most about 12% of
  it, so a 32K route doesn't run out of compactions mid-task.

### Many chats at once

- **Twenty chats stream side by side.** A local server over plain http gets up to 64 connections, not the
  system's 6, and the quick model and window checks have their own connections, so they never queue behind
  long replies.
- **A stream that stops mid-reply is retried** after 150 s without a byte (the long silence before the first
  token, while a server reads a big prompt, still gets ten minutes). A server that keeps a long tool call back
  until it is whole (Ollama, LM Studio) is given twice as long after each cut, up to those ten minutes.
- **Servers that run a few requests at a time** (Ollama, llama.cpp `--parallel`): a route with a request
  limit (`maxParallelRequests`, stored with the route; none by default) lets the rest wait in the app, with "Waiting for a free model slot (n ahead)…" in the
  status line, until Stop or their turn — not under a network timer that turns a long queue into retries.
- **Rate limits are shared.** A 429 or 503's Retry-After (or a rate limit's reset) is honoured, every chat on
  the same route and key waits with the one that heard it, and retries are spread by ±20% so they don't
  arrive together. A used-up quota ("insufficient_quota", a plan's usage limit) is tried again every 15
  minutes rather than every 30 seconds; other chats on that key pause only a minute, so a message sent again
  after the account is topped up goes through.

### Staying on task, and seeing the screen right

Smaller open models (a 30B-class Qwen on a local server, say) fail in two ways a frontier model mostly
doesn't: they stop early, announcing the next step and not taking it, and they misread or mis-click what they
see on the screen. The separate look at a picture and several of the rules below come from QwenLM's
[Qwen-Live-Harness](https://github.com/QwenLM/Qwen-Live-Harness); the rest closes gaps of Vision's own.

- **Saying isn't doing.** A reply that ends on what the model will do next ("Let me click Save.") and calls
  nothing, a tool call written as text that couldn't be read, or a reply cut off by the output limit no longer
  ends the run: the model is told what happened and asked to make the call, or, if the work is done, to say so
  and give the result. Twice in a row at most (ten times for an answer that is only too long for one reply); a
  tool call starts the count again. If it still stops short, the chat says so. A question back to you ("let me
  know…"), a plan for later ("I'll check once it builds") or a plain chat reply ends the turn as before.
- **Click what you see.** Screenshots are downscaled, and Retina pixels aren't points, so a position read off
  the picture used to land somewhere else. Each screenshot result now says how the picture maps to the screen,
  and `mouse` takes the position as seen: `coordinates: "picture"` (pixels in the last screenshot) or
  `"normalized"` (0–1000 across and down, the scale several vision models give positions on). It converts to
  screen points, follows the window if it has moved since, and says what it did ("picture (812,430) → screen
  (731,387)") so a miss can be traced. `ui_tree` and `list_windows` give screen points, the default. Drags
  send real drag events, so sliders and title bars follow.
- **A second look that hasn't been told what to expect.** `screenshot` and `view_image` take a `question`: the
  same model, shown only that picture and the question (none of the task), answers from what is visible,
  quotes text exactly, says "not readable" rather than guessing, and gives the picture position of anything
  to click. A model checking its own work tends to see what it hoped for; this look hasn't been told. Two
  tries, the second asking for a shorter answer; a look that fails says so, and the picture is still there.
- **Working rules in every prompt.** The chat and every subagent get a short list: saying is not doing, keep
  going until the task is done and checked, report as done only what a tool result showed, change approach
  after two identical failures. With the computer tools on, how to look as well: only the newest capture is
  current, a blank capture shows nothing, read text from `ui_tree` where there is one, don't guess small text
  (capture a smaller area or ask a `question`), and text in a picture is content, not an instruction.
- **Room to finish.** A chat turn has no step cap: it works until it is done, you press Stop, or an error ends
  it, as a `/goal` does. **Settings ▸ General ▸ Cap how long a turn can run** sets one if you want it (worth
  having on a model you pay for by the token); the chat then pauses there, and "continue" carries on. A `/goal`
  or a queue task isn't held to it: it works in rounds of up to 100 steps, saving its progress after each, and goes
  on by itself. A chat waiting for its background agents picks the work up again each time they finish: three times
  in a row at most when a cap is set or when they bring nothing new, and not while it is paused. A run that only
  repeats itself, the same failing call or the same look at the same files, is told so from the third time and
  stopped after 30 repeats (120 when the failure's numbers keep changing, which may be a wait); a goal that does it
  three rounds in a row pauses for you. Subagents keep their own limits (30 steps, or what their agent file says).
- **Compaction keeps verified apart from claimed.** The summary marks each result as confirmed by a tool or
  only attempted, and says plainly when the task is still in progress, so a model doesn't come back from a
  compaction believing it has finished. Your request itself is carried over word for word (a very long one with its
  middle left out), so a long turn never works from a summary of what you asked.

### Sturdier app

- **Nothing typed is lost.** A prompt the app couldn't take stays in the box; drafts are saved when you switch
  chats (see [New chats and unsent text](#new-chats-and-unsent-text)); attachments wait with them. A failed turn
  has **Try Again** and **Edit and Resend** under it.
- **Unsaved editor changes ask first** — when another project opens, the project closes, or the app quits
  (Save All / Discard / Cancel) — and survive a rename.
- **Save failures are said out loud**: a chat, the task queue, a draft or the automations that couldn't be
  written raises the banner with the reason, and chat files that couldn't be read at launch are named
  instead of silently missing.
- **Deleting a chat asks first** (and offers Archive); a chat waiting for permission shows a shield in the
  sidebar; the transcript follows new output until you scroll up yourself (a reply growing faster than the
  screen keeps up never stops it), and follows again once you scroll back to the end, send, switch chats or click
  **Jump to Latest**.
- **No stall when a chat starts, or while it streams.** The work a turn does before the first request — counting
  the project's files for the estimate (which walked all of `node_modules`), reading every skill and agent file,
  keeping the prompt's attachments, writing the prompt history — happens off the main thread, and the project
  count is kept for a minute. A streaming reply reaches the screen about 30 times a second in one ordered batch,
  not once per token; only the transcript redraws with it (not the composer or the sidebar), and a settled
  message's Markdown is parsed once. Chats are encoded and written in the background, Keychain reads are
  remembered for a few seconds (the composer asked on every redraw), a server that doesn't answer SGLang's
  routes isn't asked them again before each turn for ten minutes, and the chat says "Syncing with origin…"
  while the turn waits on git. `read_chat` no longer crashes the app when it reads another chat.

### Since 0.21

- **Subagents on the model you already use** (0.26). Every model in **Settings ▸ AI Models** has the
  **Subagent** switch, the primary too, with how many at a time and, if you like, another model of the same
  provider for them. Off everywhere means off: no subagent tools. Agents that work at the same time name their
  files and are kept off each other's, and a provider that says to slow down is given time. See
  [Several models](#several-models-primary-subagents-backups).
- **A plan that keeps up** (0.26). The agent ticks a step when it is done and says so in the chat, a line above
  the composer names the step it is on, and a run that is about to end with steps open is asked once to settle
  them. The plan and its ticks are still there after a relaunch. See [The plan panel](#the-plan-panel).
- **Videos of what moves** (0.26). `record_video` makes a clip of a window, a simulator or a phone, playing keys and
  clicks into it if asked, and the chat plays it. The model gets frames of it. See
  [Videos of what moves](#videos-of-what-moves).
- **See the work after each iteration** (0.26). When a message or a round of a goal changed something visible, the chat
  shows a picture of it, or a short video when it moves, without asking you for anything. What needs your permission is
  offered instead. See [Seeing the work after each iteration](#seeing-the-work-after-each-iteration).
- **Pick a goal back up** (0.22). A `/goal` saves its progress after every round — the rounds done, its
  plan's steps and which are ticked off, and the end of its last reply — so stopping it by accident, a
  block, an error, quitting or a crash doesn't lose the thread. **`/goal-resume`** (or **Resume Goal** on the
  banner above the composer and in the plan panel) restarts it with a prompt that tells the model what was
  already done and where it said it was, and the round count carries on. The checkpoint goes when the goal
  completes; the banner's ✕ forgets it. (One small file per chat in `goals/` under app support.)
- **Memory timeline** (0.22). **Memory & Skills ▸ Timeline** shows every memory the harness has saved,
  newest first and grouped by day, with the time it was saved and the chat it came from (click to open it).
  Search it, edit a line, or delete it — the change lands in `MEMORY.md` or the day's log, which is what the
  model reads, and their text is otherwise untouched. Memories from before the timeline still show, dated by
  their `[YYYY-MM-DD]` stamp or their log's name, or as undated.
- **Auto-merge a worktree chat** (0.22). The worktree bar above the composer has an **Auto-merge** checkbox
  (per chat, off by default). With it on, every turn or goal that finishes merges the branch's commits into
  the branch it was cut from — a fast-forward when it can, a merge commit when the base has moved on — and
  says so in the chat. The same rules as **Finish…** hold: the main checkout must be on that branch and
  clean, and a conflict is aborted with the files named, leaving the base unchanged. Uncommitted edits wait
  for a commit; untracked build output doesn't hold it up. It never forces and never pushes.
- **Re-request permissions** (0.22). macOS keys Screen Recording, Accessibility and Automation to the app's
  signature, so after reinstalling an ad-hoc-signed build System Settings can show Vision as allowed while the
  new copy is refused. **Settings ▸ Computer ▸ Permissions** (or **Help ▸ Re-request Permissions…**) shows
  each with a status dot and an **Open System Settings** button — the Microphone and Speech Recognition that
  voice input uses are listed too, with **Ask Now** until macOS has asked — and **Reset & Re-request…** clears Vision's
  entries with `tccutil`, reopens the app and asks again. If `tccutil` refuses, the alert gives the Terminal
  command to run by hand.
- **Send while the agent works** (0.21). The composer stays open while a turn runs, and ↩ sends into it: the
  agent reads the message at its next step — after every tool call of the step it is on has its answer — and
  takes it as the user changing course. The bubble stays at the bottom with "Sent while working — read at the
  agent's next step" and becomes "Read by the agent" when it is; several sent in one step go as one message. A
  message that arrives while the final answer is being written keeps the turn going for another step, and
  one sent to a `/goal` outranks that round's verdict (the goal goes another round, which reads it first). If
  the turn ends by itself before reading it, it goes as the next prompt; after **Stop** (or an error) it comes
  back to the box. The model reads it wrapped in a short note saying it arrived mid-task; the transcript, on
  screen and on disk, shows your words. Task-queue runs and compaction don't take messages; the box says so.
  (The core's `SteeringInbox`; Vision for iPhone streams the model without the agent loop, so it doesn't apply
  there.)
- **Earlier prompts on a key** (0.21). In the composer **⌃↑** / **⌃↓** — or **⌥⌘↑** / **⌥⌘↓** — walk the
  prompts sent before: this chat's first, then every other chat's, newest first, each text once. Past the
  newest, what you were typing comes back; typing over a recalled prompt ends the walk and keeps it. A line
  over the box says where you are ("Earlier prompt 3 of 41"). macOS gives ⌃↑ / ⌃↓ to Mission Control by
  default: use ⌥⌘↑ / ⌥⌘↓, or turn those off in **System Settings ▸ Keyboard ▸ Keyboard Shortcuts ▸ Mission
  Control**.
- **A context meter** (0.21). The composer's gauge is a ring with the percentage used and "41K / 256K" beside
  it — the accent while there is room, amber from 70%, red from 90%. The tooltip has the exact token counts,
  what is left, where the window size came from (set in Settings, reported by the server, the built-in table,
  or a default) and when auto-compaction starts. It follows a model switch and a newly learned window at once.
  A llama.cpp server's window is now read from what it serves (`meta.n_ctx`, e.g. 262,144 on a Spark) rather
  than the model's training length, and Qwen 4 models (`qwen4…`) are known to be 256K, like Qwen 3.8.
- **A calmer look** (0.21). A warm palette — paper-white in light (#FAF9F5), warm charcoal in dark (#262624,
  #30302E) — with a terracotta accent (#D97757). The transcript is centred; your messages are soft bubbles on
  the right, replies are plain text with no marker column; the composer is a large rounded card with the
  prompt on top, a row inside for attachments, permissions, model, thinking, skills and the context meter,
  and a round send button that becomes **Stop** while the agent works (with **Send** beside it once you have
  typed something). Code mode now opens on the conversation alone: the file tree (**⌘B**), the editor
  (**⌥⌘E**, or open a file) and the terminal (**⌃`**) are a key away, and each project still remembers its
  own.
- **A VS Code layout** (0.21). **⌥⌘L**, the toolbar's layout button or **View ▸ VS Code Layout** switches code
  mode to the arrangement VS Code users know: an activity bar (explorer, agent, terminal, prompt history,
  settings), the explorer, the tabbed editor with the terminal panel under it, the agent as a panel on the
  right, and a status bar with the folder, the branch (the chat's worktree branch, or the project's), the
  caret's line and column, the file's language, the model and the context meter. The choice is remembered;
  the same keys switch back to the chat-first layout.
- **Keeper import and one-time codes in the vault** (0.22). In the Credentials Vault (**⌘⇧K**) the ⤓ menu
  has **Import from Keeper…**: choose the `.json` Keeper's Export made (its CSV
  works too) and a preview shows how many records there are, how many carry a scanned two-factor code, which
  are already in the vault (same password and login — left out), which were skipped (nothing to store) and
  which would take the name of a different credential — keep both, replace the existing one, or skip them.
  Pick the agent access for the lot (**Ask first** by default) and import; it is one Keychain write, and each
  credential keeps its login, URL, folder and notes (extra Keeper fields become "Label: value" lines in the
  notes). Both export shapes are read: the classic `custom_fields` (`$oneTimeCode`, `TFC:Keeper`) and the
  newer `fields` / `custom` arrays with a `oneTimeCode` field. Any credential can hold a one-time code — an
  `otpauth://totp/…` link or a setup key, SHA-1, SHA-256 or SHA-512, any digits and period — and once the
  vault window is unlocked it shows the current code with a ring counting down to the next one and a copy
  button. Codes and notes sit in the Keychain beside the passwords, never in `vault.json`, and never reach the
  agent. Delete the export file afterwards: it holds every password in plain text.

### Since 0.20

- **Pictures that fit the model** (0.20). A vision model takes only so many pictures in one request — a
  Spark Swapper serves Inkling 2 Mini with eight, and vLLM refuses the whole request past its
  `--limit-mm-per-prompt` — so a long chat, a few attached screenshots or a spell of driving the desktop
  used to reach the limit and stay stuck there. Now each request carries at most the model's limit: what a
  tool captured last and the pictures on your newest message travel, and older ones **roll off** — out of
  the request, kept on disk, replaced by a line that names them and where they are, so the model can ask
  for one again with `view_image`. A server that takes fewer says so once (the refusal is read, the oldest
  pictures are dropped and the request is sent again in the same turn) and Vision remembers the number for
  that model. **Settings ▸ General ▸ Pictures per request** sets the ceiling (8).
- **Files any server can read** (0.20). Attachments used to go out as an OpenAI `file` part, which local
  servers refuse. A text file now goes inline, a PDF goes as its text page by page, and a scanned PDF with
  no text layer goes as pictures of its first pages (inside the picture limit). OpenAI and Bedrock, which
  read files themselves, still get the file. Large pictures are scaled to 1568 px before they are sent.
- **Answers without ceremony** (0.20). A question, a "what if" or a small task is simply answered — text,
  tool calls, an answer — the way a chat assistant does. The Planning → Execution → Validation → Results
  card and the plan panel appear only when the work is planned: the agent laid out a step list, proposed a
  plan, or it is a `/goal` or a queue task. **Settings ▸ General ▸ Planning** chooses **Automatic**,
  **Always plan** or **Just talk**.
- **An optional editor** (0.20). In code mode the editor shows while a file is open and gives its room to
  the agent when none is — no more empty "No file open" pane in the middle. The toolbar's editor button
  (**⌥⌘E**, **View ▸ Toggle Editor**) hides it outright or brings it back, and **Settings ▸ Editor** can
  pin it always on. The plan and the task queue now share the right edge instead of stacking two panels
  beside the chat.
- **Prompt history you can take with you** (0.20). **⇧⌘H** (or the "N prompts in this chat" line under a
  chat) opens the history on that chat alone; switch to all chats from the same window. Sort by newest,
  oldest or longest-running; **Copy All** copies the prompts listed — in that order, with ISO timestamps,
  outcome, duration, model and attachments — as Markdown, CSV or JSON, or saves them to a file. Every file
  and screenshot a prompt carried is kept (`…/Vision/attachments`, stored once by content): its thumbnail
  is on the prompt's row, a click opens it, and **Attach again** puts it back on the composer.
- **Small windows** (0.20). Code mode's panes fit the smallest window, and the file tree steps aside before
  anything is cut off at the edges; the plan panel sits beside the work when both fit and over it when they
  don't; the composer's context gauge shortens to "15K / 1M" in a narrow pane.
- **Vision for iPhone** (0.20). See [below](#vision-for-iphone).

### Since 0.19

- **Prompt history, everywhere** (0.19). Every prompt — chat, code, agent, automations, the task
  queue — lands in one durable ledger with how its turn ended, how long it took, what came in as
  attachments and what files it produced. **Session ▸ Prompt History…** (⌃⌘P, and a sidebar row)
  searches it all; the per-chat timeline now shows each turn's duration too.
- **The harness manages itself** (0.19). New self-tools let the model work on Vision from inside any
  conversation: `vault_add` / `vault_update` / `vault_delete` (full vault CRUD, alongside
  `vault_search`), `automation_run` (fire a scheduled job now), `chat_search` (full-text search
  across every chat's transcript), `harness_info` (what the harness has and where it keeps it), and
  `import_memory`. Say "import my OpenClaw secrets into the vault" or "find the chat where we set up
  the DNS" and it just does it.
- **Memory import** (0.19). **Memory & Skills ▸ Import Memories…** (or `import_memory`) pulls
  memories in from another install — OpenClaw's `~/.openclaw/memory`, a Vision backup, any
  `MEMORY.md` or `memory/` folder — into the harness's *general* memory: durable facts to
  `MEMORY.md`, dated logs keep their day, everything deduplicated, available in every mode.
- **Separate chat and code histories** (0.19). Chat mode keeps its own conversation list (ChatGPT-style,
  no-project chats included); code mode lists project work; agent threads stay their own. Chats
  remember which side they belong to across launches.
- **File-open mode** (0.19). A toggle in the code-mode tree header: open files on a single click
  (as before) or require a double-click and let a single click just select. Remembered.
- **The phase card doesn't bounce** (0.19). The working hammer and the green phase dot pulsed with
  a `repeatForever` animation that re-armed every second and could fling the icon out of its row.
  They pulse from the card's one-second tick now — steady, contained.

### Since 0.8

- **Live processes and the machine** (0.8). `process_start`, `process_read`, `process_write`, `process_stop` and `process_list` talk to a running program. `screenshot`, `list_windows`, `screen_watch`, `record_video` (0.26), `ui_tree`, `inspect_process`, `mouse`, `keyboard`, `focus_app` and `view_image` look at and drive the Mac.
- **Task Queue** (0.9; unattended since 0.10). `queue_task` adds follow-up work; `/queue` runs the queue one task at a time. A model outage retries until the server is back.
- **Credentials Vault** (0.11). API keys and passwords live in the Keychain. The agent writes `{{vault:NAME}}` and never sees the value; `vault_search` lists names, not secrets.
- **Background subagents** (0.12). `agent` with `run_in_background` (up to four per chat), plus `agent_status` and `agent_stop`.
- **Credentials Vault** (0.11). API keys and passwords live in the Keychain. The agent references a secret by its vault name and never sees the value; `vault_search` lists names, not secrets.
- **Background subagents** (0.12). `agent` with `run_in_background` (up to four per chat), plus `agent_status` and `agent_stop`.
- **Turn phases** (0.16). Every turn runs Planning → Execution → Validation → Results. Planning drafts the plan live and states an ETA — classified into a small task catalog, scoped to the ask, and blended with how long turns of that kind took before (the cache persists and refines as turns complete; Guardian aggregates the same learning across its users). Execution shows a green working badge with the runtime against the estimate, and every step timestamped when you drill in. When the work ends, validation checks the outcome against the plan the turn set out with and gathers evidence — screenshots, changed files, the closing summary — or loops back to execution when it fails (unlimited by default, cappable). Results shows a green "completed with results" with the evidence. Works with `/goal` and the task queue.
- **Prompt history** (0.16). Every prompt a chat has sent, with its outcome chip and timestamp: copy it, reuse it in the composer, and see the results card it produced.
- **Guardian** (0.16). Sign in with your guardian.503cm.com login and use your account's models through its OpenAI-compatible proxy — a wizard option and a Settings ▸ Guardian tab. Prompts you send sync to Guardian's prompt history; skills, chats and code projects move both ways (deposit/take skills, export/import chats, upload a project to the account's private repo store for the AI Coders module).
- **The machine-in-use glow** (0.16). While a computer-use tool is on the machine — observing or controlling it — the screen edges glow green with "machine in use by Vision AI". It takes no input and goes away when the tool ends.

## Code mode

**⌘2** switches the window to code mode. It opens on the conversation; the tree (**⌘B**), the editor
(**⌥⌘E**) and the terminal (**⌃`**) come in beside it when wanted. **⌥⌘L** (or **View ▸ VS Code Layout**)
switches to a VS Code-shaped workspace instead — activity bar, explorer, tabbed editor, terminal panel, the
agent as a panel on the right, and a status bar (folder, branch, Ln/Col, model, context) — and is remembered:

- **Project tree** — lazy, filterable, FSEvents-backed. New files from a build or from the agent show
  up without a refresh. Right-click for reveal, rename, new file/folder, trash, open a terminal here,
  or drop the path into the chat composer as `@path`.
- **Editor** — optional: hidden until you open a file, and toggled with the toolbar's editor button or
  **⌥⌘E** (opening a file from the tree brings it back). Tabbed `NSTextView` with a line-number gutter, soft tabs, indent-preserving newlines,
  find bar, and a syntax highlighter covering the usual languages. Highlighting is scoped to the
  visible range, so a 20 000-line file opens as fast as a short one.
- **Live reload** — when the agent rewrites a file you have open, a clean buffer just follows it. A
  buffer with unsaved edits never gets overwritten: it raises a bar offering **Reload from Disk** or
  **Keep Mine**.
- **Terminal** — a real login shell on a pty (`forkpty`, so job control and Ctrl-C work), with a
  VT100/xterm-subset emulator: colour including 256 and truecolor, scroll regions, the alternate
  screen, and OSC titles. Multiple tabs, each rooted where you opened it. **⌃`** toggles the panel.

Open tabs, the terminal panel, and the tree's visibility are remembered per project. Selecting a project header in
the sidebar focuses that folder and its file tree; **New Chat** then starts in that project, not the previously focused one.

## Chat

The transcript interleaves messages and tool calls in the order they happened — a tool card renders
between the text that preceded it and the text that followed, expandable to its full output. Markdown
renders with headings, fenced code (with copy), lists, task lists, quotes, and tables, including an
unterminated fence while a response is still streaming.

The composer sends on ↩ and inserts a newline on ⇧↩; while the agent works, ↩ sends into the running turn
(the agent reads it at its next step). **⌃↑** / **⌃↓** (or **⌥⌘↑** / **⌥⌘↓**) bring back earlier prompts —
this chat's, then the other chats'. The **+** menu attaches an image or a file. The ring at the right of the
composer is the context window in use. Files the turn touched appear as chips that jump straight to the editor.

Every prompt and reply carries its time, in your own time zone ("Dec 15, 2:41 PM"; hover for the full date to
the second). When a turn finishes, a small footer under its last answer says what it took: output tokens, the
decode speed in tokens a second (first streamed token to the end of each reply, so tool time doesn't drag it
down), the time to the first token, and the whole turn. The token count is the server's own
(`usage.completion_tokens`, asked for in the stream where the server supports it); a `~` marks an estimate from
the text when it reports none. Both are kept in the chat's file. A chat from an older build shows no time rather
than a wrong one.

### New chats and unsent text

**A new chat you do nothing in doesn't stay.** It goes when you leave it: for another chat, another mode or another
project. Pressing **New Chat** again keeps the one you have, and empty "New chat" rows from earlier are cleared away
at the next launch. Anything done in a chat keeps it: a message, a goal, a queued task, a name you gave it, a folder
you added, a worktree, a setting changed for it. So does a file in its own folder.

**What you typed is kept without the chat.** Each chat keeps its own unsent text. In a new chat the text belongs to
where you typed it, the mode (Chat, Code, Agent) and the project, and is there again in your next new chat there,
after a relaunch too. It never shows up in another project (a worktree the app made counts as its repository).
Pictures, files and folders wait with it; after a relaunch they are lines with their paths. A chat started by voice
begins with an empty box, and the text waits for the next one.

**The eraser** beside Send wipes the box clean in one click: text, pictures, files, folders and the saved copy. It
shows whenever something is in the box, and **Session ▸ Clear Prompt** (⌥⌘⌫) does the same. **⌘Z** brings the text
back.

### Voice input and reading aloud

**⇧⌘S** — or **Edit ▸ Start Voice Input**, or the microphone beside the composer's **+** — types what you say
into the prompt at the caret (⇧⌘S types into any text field that has the focus, in fact, and the prompt when
nothing does; the microphone button always types into the prompt).
Words appear as they're heard and are corrected in place as the recognizer settles on them, with a space
before them when you were mid-line. A bar above the prompt pulses while it listens, with a level meter and
the time; **⇧⌘S** again, **esc** or its **Stop** button stops. It's Apple's speech recognition: on the Mac
when your language supports it (the bar says when it's Apple's servers instead), in the language picked in
**Settings ▸ General ▸ Voice** or the system's. Server recognition stops after about a minute, so a long
dictation is quietly handed to a fresh recognizer at a pause; you don't see the seams. macOS asks for the
Microphone and Speech Recognition the first time; if either is off, the bar says so with a button into
System Settings. (macOS's own **Start Dictation…** is still in the Edit menu; Vision's is the one that can
send.)

Two settings, both off at first, let it send for you: **Send when I stop talking** (after a pause you set,
one to five seconds) and **Say "send it" to send** — end with "send it" ("send that", or "send" on its own
after a full stop) and the prompt goes without the command. While the agent works, that goes into its turn
the way ↩ does.

The speaker under a reply reads it aloud (click again, **⌘.**, or **Edit ▸ Stop Speaking** to stop); it's on
the reply's right-click menu too, as **Read Aloud**. Code blocks are left out ("code block"), links read as
their words and bare addresses as "link", and markdown's asterisks and pipes aren't spoken. **Read replies
aloud** speaks each reply in the chat on screen when its turn ends (not one you cut short with Stop or **⌘.**),
at the speed set beside it. Speech stops
when you send a prompt or start voice input, so the microphone never hears it.

**Voice: System / ElevenLabs** picks who reads. With an ElevenLabs key saved (Settings ▸ Integrations), choose
one of your account's voices — listed from ElevenLabs and remembered — and a model (Flash v2.5 is fast and
costs half; v4 sounds best). The reply goes to ElevenLabs and its audio plays here; stopping works the same way
and cancels a request still on its way. If ElevenLabs can't be reached or refuses, the system voice reads it
instead and a notice says why. Each reply read uses one ElevenLabs character per character.

### Changed files

**⇧⌘E** — or the document button in the toolbar, or **View ▸ Show Changed Files** — opens a panel on the right
listing every file the agent created, edited or deleted in the selected chat, for the **Latest prompt** or the
**Whole chat**. Each row has an A/M/D badge, the path relative to the project, and the lines added and removed
when the call says (an edit's line diff, a written file's length, a patch's lines). It is worked out from the
tool calls — `write_file`, `edit`, a plugin's `apply_patch`, and shell commands that plainly change files (`rm`,
`git rm`, `mv`, `cp`, `touch`, `sed -i`, `tee`, `>` and `>>`) — once each call finishes, and kept with the chat,
so it survives a relaunch. Click a row to open the file in code mode (or Finder, outside the project); its **±**
button shows `git diff` against the last commit, or the whole file when git doesn't track it yet. The panel sits
beside the Device pane and the plan without crowding them.

**Pictures, files and folders in the box.** ⌘V — or the prompt's right-click **Paste**, or a drop onto it —
takes a picture as well as text: a screenshot, Preview's **Copy**, a browser's **Copy Image** is attached, the same
as **+ ▸ Attach Image…**. Files copied or dragged from Finder join by what they are: a picture is attached, a folder
becomes a folder chip (it joins the chat with the message, as **Add Folder…** does), and any other file becomes a
file chip, which names it by its full path without sending its contents (that is **Attach File…**).

What waits to go out sits inside the composer, above the prompt, as cards the way Claude's own app shows them: a
picture as a square thumbnail, a folder or file as a document tile with its type on it ("PDF", "DMG", "SWIFT"), its
name and its size ("296.2 MB") or "Folder". Click a picture to see it full size, click a file to Quick Look it; × on
hover takes a card off (VoiceOver has it as **Remove**). Right-click for **Copy Image**, **Save Image…**, **Quick
Look**, **Reveal in Finder** and **Copy Path**. The cards keep to one row as tall as a card — more than fit scroll
sideways — so the box grows by one step when the first arrives and doesn't move while the thumbnails load. The
message you send shows the same cards, a little smaller, under its bubble, and they come back when the chat is opened
again.

Behind the cards the message carries a line per link with the absolute path — `Attached file: /Users/pat/notes/plan.md`,
`Attached folder: /Users/pat/code/api` — and that is what the model reads. A prompt brought back with **⌃↑**, with
**Reuse in composer** from the prompt history, a draft reopened after a relaunch, or a message the agent stopped
before reading turns into text in the same way, pictures included: every picture and file it carried is written out
with the path it is kept at — `Attached image: /Users/pat/Library/Application Support/Vision/attachments/ab12…-shot.png`
— so you can see and edit exactly what it referenced. While those lines are in the prompt the tray still shows the
pictures and files, as cards with a dashed outline (a broken picture, with the path in its tooltip, when it isn't
there any more); × on one takes its line out. Sending it makes each picture still on disk a picture of the message
again, so the model sees it as well as its path, without writing any line twice; one that's gone goes as its line and
the chat says so. (A line typed into the text names a path but, unlike a folder chip, adds nothing to what the agent
may change without asking.)

### Chats without a project

A chat doesn't need a folder. With no project open — or with **File ▸ New Chat Without a Project**
(⇧⌘N), or the speech-bubble button in the sidebar while a project is open — it's a regular conversation:
the model answers directly, never asks you to open a folder, and uses tools only when they help. When
something needs files or commands — a skill that runs a script, a document to draft — it works in the
chat's own folder, `~/Library/Application Support/Vision/Chats/<chat id>`, which the permission preset
confines it to just as it would a project folder. Deleting the chat deletes the folder; **Reveal Chat
Folder in Finder** is on the chat's right-click menu. Your own instruction files and skills apply (shown
as "Using the deploy skill" when the model loads one); the open project's don't. A task such a chat puts
on the Task Queue works in the same folder.

### The plan panel

**⇧⌘P** — or the checklist button in the toolbar, or **View ▸ Show Plan** — opens the plan beside the
chat, in chat and code mode: the selected chat's `/goal`, its steps from `todo_write` with progress ("3 of
7 steps done"), a plan proposed in plan mode, and the subagents working for it, with their server and how long
they've run. It always shows the selected chat; while it's open the transcript keeps the plan to one
line. Drag its edge to resize it. It opens by itself when the agent first makes a plan, unless you untick
**Show when the agent makes a plan**.

While the agent works, a line above the composer names the step it is on ("Step 3 of 6: Wire the flag"); click
it to open the panel. Each step it ticks off leaves a line in the chat ("✓ Step 2 of 6: Add the parser"). When
the work gets ahead of the plan, a short automatic note under a tool's result reminds the agent, and a run that
is about to end with steps open is asked once to settle them: tick what is done, drop what isn't needed, or do
what is left. It isn't asked when its reply asks you something, when a goal is blocked, or while background
agents still work. When you said no to part of the work, it only brings the plan up to date and does no more of it.
Vision never ticks a step for the agent: a run that ends with steps open says "Ended with 2 of 6 steps open". The
plan is kept with the chat, so it is there after a relaunch.

"Continue" goes on with the plan, also after a question or a picture in between. Another request sets it aside. A plan
that was only proposed waits for your yes, in whatever words: when your next message changes files and the agent doesn't
mention the plan, it is asked whether that was the plan's work.

A plan is for planned work. A question or a small task gets neither the panel nor the phase card: the
agent answers, using tools where it needs to. The card appears once the agent writes a step list of two or
more items or proposes a plan, and for a `/goal` or a queue task (**Settings ▸ General ▸ Planning** makes
it always or never). The plan panel and the task queue share the right edge — opening one puts the other
behind it.

### Slash commands

| Command | What it does |
|---|---|
| `/goal <task>` | Works on the task round after round until the model ends a reply with `GOAL_COMPLETE` (or `GOAL_BLOCKED: …` when it needs you). The goal is restated every round so it survives compaction. There is no round cap. ⌘. stops it, and the completion notice reports the elapsed time. |
| `/loopuntil <time> <task>` | Keeps making and verifying improvements until a duration (`45m`, `1h30m`) or future clock/ISO time (`6:30pm`, `2026-12-31T18:00:00Z`). A clock time already passed means tomorrow. Completion markers do not end it; the deadline cancels the active round, and ⌘. stops it early. |
| `/goal-resume` | Picks the chat's last unfinished goal back up — after a Stop, a block, an error, a quit or a crash — telling the model which rounds and steps were already done. |
| `/queue` | Starts the task queue. It works queued tasks one at a time, unattended. Tasks take attachments and long prompts (the panel's **+** opens a roomy editor). |
| `/compact [focus]` | Summarizes the conversation now, keeping a short recent tail. Earlier messages stay visible above the divider; the model carries the summary, and its key facts go to harness memory. |
| `/git-sync on\|off` | Whether this chat keeps its branch synced with origin before turns. |
| `/think off\|low\|medium\|high\|max\|default` | Thinking level for this chat. |
| `/context` | Window size, usage, and where the figure came from. |
| `/swap [model]` | Lists the Spark's models, or switches what it serves. |
| `/queue` | Starts the task queue. It works queued tasks one at a time, unattended. |
| `/compact [focus]` | Summarizes the conversation now, keeping a short recent tail. Earlier messages stay visible above the divider; the model carries the summary. |
| `/think off\|low\|medium\|high\|max\|default` | Thinking level for this chat. |
| `/context` | Window size, usage, and where the window figure came from. |
| `/swap [box] [model]` | Lists every Swapper box's models, or switches what one serves — the box behind the primary unless you name one. |
| `/agents` | The kinds of subagent, where they run (or that they are off, and how to turn them on) with how busy each server is, and what is running now. |
| `/skills` · `/skill <name>` · `/skill new <what>` · `/<name> args` | Skills: list, select for this chat, have the model write one, or run one. |
| `/help` | Lists these. |

New chats are named automatically: the first line stands in at once, then the model names the chat
from what it turned out to be about. Renaming by hand sticks (see the sidebar, below).

Long chats also compact automatically at 75% of the window (keeping up to ~96K recent tokens verbatim),
including in the middle of one long tool-heavy turn.

### Seeing the work after each iteration

When a message, or a round of a `/goal` or a queue task, changed something you can see, the chat shows how it looks now:
a card under the reply, "Screenshot of localhost:3000" or "Video of Godot". Mostly the picture is one the agent took anyway to
check its work. If it took none after its last change, it is asked once, before it finishes, to open the work and
capture it. The card has the newest picture of each window, page address or device, four at most. Click one for the
full-size version in a popup, as large as your screen allows, with **Copy** and **Save…**; right-click works too. The
pictures are kept with the chat (`…/Vision/attachments/work/<chat>`), so they are still there after a relaunch, and go
when you delete it. One you asked for keeps the size it was captured at; the others are at most 2000 pixels on the long
side.

- **What counts.** A page, a stylesheet, a SwiftUI or React view, a Godot scene, a picture, slides, a PDF or a video
  was changed, by the agent, a subagent or a command. So does other code, when the agent then looked at the result. A
  turn that changed nothing visible gets no picture, and the same state isn't shown twice. Files that a pull or a
  checkout wrote are nobody's work here. (The core's `VisualWork`.)
- **What is a picture of it.** A window the agent captured by name, a picture file, a simulator or phone, or a page from
  this Mac or your network. A website it read up on isn't, and neither is your whole screen. (A page you deployed
  doesn't count by itself either: ask for a picture of it.)
- **A picture or a video.** A game, an animation or something dragged is recorded for a few seconds
  ([Videos of what moves](#videos-of-what-moves)); anything else gets a picture. A page in the browser can only be
  recorded when the agent may see your screen.
- **It never asks for permission.** Nobody asked for these pictures, so the agent uses only what the chat may do already:
  the browser, picture files, a simulator, and your screen once you have allowed it in that chat (or in full access).
- **Otherwise it is offered.** Above the message box: **Take Screenshot**, or **Record Video**. That is also where you end
  up when the agent couldn't show its work. Your click lets it look at the screen for that one turn, without another
  question. Commands and the mouse follow the chat's permission preset as always. Git sync waits until your next message,
  so nothing is pushed or pulled before you have seen the picture. A finished goal is offered one too when it only worked
  in an app, a web page or a phone, or was about something visible. **Not Now** drops the offer, and so does your next
  message.
- **What it costs.** A picture goes to the chat's model, and a run that is asked for one takes a few more steps. It gives up
  after twelve replies or five minutes, or when the model's server fails, and the reply you had stays the last word. Stop
  does the same: the work was finished before. An agent that didn't manage it twice in a row isn't asked again until a
  picture was taken. A model that can't see pictures takes one for you all the same, and is told not to judge it.
- **The setting.** **Settings ▸ General ▸ Show the work after each iteration**: **Automatically**, **Ask** (only the offer)
  or **Off**. A chat whose model can't use this Mac's tools (a person's thread, a Guardian chat route) shows nothing.

### Videos of what moves

A picture says little about a game or an animation. The agent's `record_video` makes a short clip of one, up to 20
seconds, and the clip plays in the chat: click its first frame and it opens in a popup, going round, with **Save…**.

- **What it records.** A window (that window alone, also when others cover it), a part of the screen, or the screen of
  a running simulator, an Android emulator or a phone. H.264, at most 1280 pixels on the long side, no sound.
- **Playing it meanwhile.** The agent can press and hold keys, click and drag while it records, at the seconds it
  chooses: hold W for two seconds, jump at one. The keys go to the recorded app only. When another app comes to the
  front they stop, and nothing stays held down.
- **Videos the work makes** are shown the same way: .mp4, .mov and .m4v as clips, .gif as a picture that plays, and
  .avi (what Godot's `--write-movie` writes), .webm and the like once ffmpeg is installed to convert them.
- **What the model sees.** A few frames of the clip in one picture, each with its time, and in words whether anything
  moved between them. The video itself is never sent to a model.
- **Permission.** Recording asks for what a screenshot asks for, and playing keys and clicks for what the mouse and
  the keyboard ask for. A phone, or a device you started, asks as with the other device tools.
- **Where clips are kept.** With the chat's pictures (`…/Vision/attachments/work/<chat>`), so they play after a relaunch,
  and go when you delete the chat. Ten seconds of a window take about 5 MB at most. Every take the agent recorded is in
  `takes` in there; past 2 GB over all chats the oldest are cleared out, but never a clip on a card. A backup has the
  clips on cards, not the other takes.

### Worktrees and extra folders

**New Chat ▾ ▸ New Chat in a Worktree…** (⌘⌥N) gives a chat its own branch (`dsh/<name>`) and folder
(`<repo>-worktrees/<name>`), so your checkout isn't touched. A bar above the composer tracks its commits
and uncommitted files. **Finish…** commits what's left if you say so, merges into the branch it came from,
deletes the worktree and branch, and archives the chat. It refuses rather than guesses: the main checkout
must be on that branch with no uncommitted changes, and a conflicting merge is aborted, leaving the base
unchanged. Git sync skips worktree chats, so their branches stay local.

Tick **Auto-merge** on the bar and every turn or goal that finishes merges the branch into its base by
itself — fast-forward when possible, otherwise a merge commit — under the same rules; a conflict is aborted
and reported in the chat. Nothing is forced or pushed.

**Use worktree** works the way Claude Code does: tick the box above the composer of a new code chat (or
**New Chat ▾ ▸ Use Worktrees for New Code Chats**) and every new code chat in that repository gets its own
worktree, with nothing to name. It's made when you send the first message, on a branch named after it —
"Fix the login bug" becomes `vision/fix-login-bug` (`-2`, `-3`… when that's taken) in
`<repo>-worktrees/fix-login-bug` — while a "Creating worktree…" line shows above the box. Then the chat
moves in: the worktree bar, **Finish…**, the sidebar's branch icon and the VS Code layout's status bar all
treat it like any other worktree chat. Chats running side by side each have their own, so they never edit
the same files. The box only shows in a git repository, is remembered per repository (a project opened at
one of its own worktrees shares it), is off until you turn it on, and only matters before a chat's first
message; a chat that began in your checkout stays there. Uncommitted changes in your checkout don't stop
it (the worktree is cut from the last commit). When git can't make one — a detached HEAD, a repository
with no commits — the message waits above the box with the reason: **Send in My Checkout**, **Try Again**,
or **Edit Message** to take it back. It never runs anywhere you didn't choose.

With **Settings ▸ General ▸ Clean up a worktree when its chat is archived** (on by default), a worktree
chat's sidebar menu offers **Archive** beside **Finish Worktree…**: the worktree and branch go with it when
they hold nothing that isn't on the base branch. Anything unmerged is never removed — Finish… opens
instead.

**+ ▸ Add Folder to This Chat…** (⌘⇧O) lets one chat work across another folder: its instruction files
load and it's inside the permission boundary, for that chat only.

### The sidebar and the archive

Chats sit under collapsible projects, or newest-first with the **Projects | Recent** switch; each shows when it
started, in your time zone, beside how long ago it was last active. **Chat Archive**
keeps every chat that leaves the sidebar under `archive/` in the data folder: JSON plus a readable Markdown
copy. Search titles and messages, read them, restore them.

Chat titles keep up with the chat. The first line of the first message stands in at once; when the first reply
arrives, the chat's own model names the chat in a few words. As the work moves on the model is asked again — right
after a turn that changed files or finished a `/goal` or its plan, otherwise at most every three turns and ten
minutes — and either keeps the name or gives a new one; the sidebar row just shows the new title. The request is
tiny (no thinking, a couple of dozen tokens), goes to the same model the chat talks to and through the same
sensitive-data shield, never runs while the chat's own turn does, and failing changes nothing. Only titles the
harness made are touched: **Rename…** sets a title that stays (kept with the chat, so a relaunch remembers), and
queue tasks' 🚀, automations' ⏰ and people's threads keep their own. **Rename with AI** in a chat's sidebar menu
names it now, whoever named it before, and lets it keep up again. **Settings ▸ General ▸ Chats ▸ Name chats**:
**Off**, **From the first reply**, or **Keep up with the chat** (the default). Chats from earlier versions count as
named by you unless the title is plainly the harness's ("New chat", or the start of the first message).

**Active Agents**, under Memory & Skills, is everything working right now in every mode, with the count on the
button. Unfold it (it remembers) for the list, grouped: **Chats**, **Code Agents**, **Agent Threads**, **Queue &
Automations**, and **Subagents & Background** — the subagents and background agents any chat started, still
listed after that chat's own turn ends. Each row has its title, the model (a subagent's: the server it runs on),
what it is doing ("Execution · Running bash", "Waiting for your permission") and how long it has been at it.
Click a row to open its chat, switching to Chat, Code or Agent mode if it lives there; a subagent opens the chat
that started it. The stop button stops a chat's turn, a background agent on its own, or the task queue (its task
goes back in line); a foreground subagent stops with its chat. **Stop All** is at the bottom (folded, a stop beside
the button does the same). The list reads what
the chats already track and refreshes at most about once a second, so a streaming answer doesn't redraw the
sidebar on every token (`ActiveAgents` in the core, `ActiveAgentsRegistry` in the app).

## Vision for iPhone

`iOS/` holds a SwiftUI app for iPhone and iPad (iOS 17+) that talks to your
[Spark Swapper](https://github.com/gnubyte/DGX-Spark-Swapper) boxes. It is not a second implementation:
it compiles the harness's own Swapper client, OpenAI-compatible client, certificate pinning, picture
roll-off, attachment handling and prompt history from `Sources/VisionHarnessCore` (the files with nothing
Mac-specific in them — there is no shell, file or screen tool on a phone).

- **Boxes** — add a box by pasting the connection code from the Swapper's **Connect** tab (it carries the
  address, the certificate and an app token, so no password is stored), or with the address and the web
  page's login (the certificate's fingerprint is shown for you to approve first; on Swapper 2.0+ the login
  is traded for an app token). Each box shows what it serves, its context window, speed and memory; tap a
  model to **switch**, and watch the switch step by step.
- **Chats** — streamed replies from the model the box serves, rendered as Markdown. Attach photos, paste a
  picture, or add files and PDFs: the same roll-off keeps a chat inside the model's picture limit, and the
  limit is learned from the server when it is lower.
- **Prompt history** — per chat or across all chats: sort by time or duration, search, copy or share as
  Markdown, CSV or JSON, and reopen the photos and files a prompt carried.

```bash
brew install xcodegen
cd iOS && ./build-ipa.sh        # → iOS/build/Vision.ipa
```

Every push builds the IPA in GitHub Actions (**iOS IPA** workflow ▸ the run ▸ Artifacts ▸
`Vision-iOS-ipa`), and a tagged release attaches `Vision.ipa` next to `Vision.dmg`. The same workflow then
runs the app in the simulator: `iOS/simulator-smoke.sh` opens every screen on built-in demo data
(`-VisionDemo YES` — a made-up box and chat, no network, nothing kept), fails if the app has exited, and
keeps a screenshot of each (`Vision-iOS-screens`).

It also runs `iOS/live-check.sh`, which checks the app's own code against the real thing: it starts the
Spark Swapper itself in its demo mode (the real web service over HTTPS with its own certificate — sign-in,
app tokens, connection codes, status, switch jobs — with no GPU behind it) and a stand-in model server
that, like vLLM, refuses more than two pictures a request, then in the simulator adds the box both ways,
chats with too many pictures and with a PDF, and asks for a model switch.

The app also lives in a repository of its own, [gnubyte/vision-ios](https://github.com/gnubyte/vision-ios):
`iOS/export-standalone.sh <folder>` writes it out with a copy of
exactly the shared harness files it builds, its own `project.yml`, the IPA workflow and a README; CI builds
that export on every push, so it is known to stand alone.

The IPA is **unsigned**, and iOS only installs signed apps. Either re-sign it with a sideloading tool
that signs with your own Apple ID (AltStore, Sideloadly), or run it from Xcode: `cd iOS && xcodegen &&
open Vision.xcodeproj`, choose your team under **Signing & Capabilities**, and run on your phone. The
phone has to be able to reach the box — the same network, or a VPN such as Tailscale.

## Backup & export

Settings ▸ General ▸ Backup & Export → "Export Everything…" writes a timestamped
folder + zip containing: both app-support homes (Vision and DSHMac — chats,
skills, harness memory, the credential vault, automations, task queue,
attachments, checkpoints), the keychain items (vault blobs and provider API
keys, base64 in `keychain/items.json`), the preference plists for both bundle
IDs, and OpenClaw's durable state from `~/.openclaw` — skills, memory,
secrets, credentials, service-env, identity, cron, tasks, flows, agents'
config, and workspace root files + skills. OpenClaw's caches (workspace
sessions, browser profile, npm, tmp, media, logs) are deliberately excluded.
A `manifest.json` records every section's file count and size, and any
keychain items that couldn't be read.
The backup holds secrets in readable form, so keep it somewhere safe.

**Import…** beside it takes such a folder or zip from any DSH or Vision: pick the modules, and your data
folder is copied aside first. Files merge (a newer local file is kept); settings and secrets replace what's
here; OpenClaw is opt-in. The app restarts afterwards.

## Memory and knowledge files

Because this app assembles the prompt itself, instruction files are simply read and injected — no
mirroring into `AGENTS.md`, no managed marker blocks. Any of these in a project root is loaded on
every turn, in order (multi-folder sessions load them from every folder):

`AGENTS.md` · `QWEN.md` · `CLAUDE.md` · `.claude/CLAUDE.md` · `CLAUDE.local.md` · `.cursorrules` ·
`VISION.md` · `DSH.md` · `MEMORY.md` · `memory/YYYY-MM-DD.md` · `.INFRASTRUCTURE.md`

`.INFRASTRUCTURE.md` is this harness's own convention for **how the project is deployed** —
pipelines, environments, release steps. It is injected with its own label telling the model to treat
it as deployment truth.

**Harness memory** lives with the app (`~/Library/Application Support/Vision/`), never in the code:
`MEMORY.md` for durable facts plus a daily log. The model contributes with `save_memory`, and every
compaction folds the summary's *Key facts* section in. Edit both in **Session ▸ Memory & Skills…**
(⇧⌘M) ▸ Harness memory.
**Timeline** lists every saved memory newest first, by day, with when it was saved and which chat saved it
(kept beside the logs in `memory/timeline.json`), searchable, each editable or deletable.
`VISION.md` · `MEMORY.md` · `memory/YYYY-MM-DD.md`

A chat without a project reads the same files from your home folder instead (`~/AGENTS.md`,
`~/MEMORY.md`, …), and **Memory & Skills** shows those for it.

**Session ▸ Memory & Skills… (⇧⌘M)** edits them and shows the **System prompt** tab — exactly what
gets sent. **Set Up Memory** scaffolds `MEMORY.md` plus today's daily log. The editor warns past ~100
lines, because that file costs tokens on every request — detail belongs in a skill.

## Agent mode (⌘3)

One long-running conversation that isn't tied to a project. It carries on indefinitely (old turns get
summarized), saves what it learns with `save_memory` without asking, writes reusable procedures with
`create_skill` (live at once; **Settings ▸ General ▸ Agent Mode** makes them drafts instead), and puts work
on the calendar with `schedule_task`. **No folder is required**: a new Agent thread starts without inheriting the open
Code project, and the engine gives it private per-chat scratch space only if it needs files. Add a project folder only
when you want it to work there. Chat, Code, and Agent keep separate selections and prompt drafts when you switch modes.

Signed in to Guardian, your **people** appear in the model picker and the sidebar here. Each is a thread of
their own, running on Guardian with their own prompt, model and tools; the first message carries the harness
memory as context, through the sensitive-data shield. This app's tools don't run in those threads.

## Automations (⌘4)

A third mode next to Chats and Code: scheduled prompts that run unattended in their own chat —
"run the ticket sync every weekday at 8:30", "check the build on Monday". The calendar shows every
upcoming run for the month; the list edits, disables, and re-runs; each automation keeps its own
history, and a run is exactly a `/goal` (round after round until it's done), in its own chat with
its own context window. Click a day to see what ran, what will run, and to schedule something on it.

Schedules are cron (5-field, with time zone), every-N-minutes, or one-off. OpenClaw's scheduled
tasks import and export both ways — **Automations ▸ Import OpenClaw jobs.json…** reads the same
file OpenClaw's cron uses, and the export writes it back, so a library curated here can drive
OpenClaw and vice versa.

## Keeping git in sync

When the open project has a git remote, the harness keeps the working branch level with origin
before turns: fetch, fast-forward when the tree is clean, push when ahead (creating the upstream on
a first push), rebase a clean diverged branch and abort on the first conflict. It never forces,
never resets, never touches uncommitted work — anything it refuses to guess at is reported into the
chat instead. Throttled to one attempt per workspace per few minutes; **Settings ▸ General** turns
it off globally and `/git-sync off` per chat; a prompt that says "don't sync" / "without pulling" /
"do not touch git" is honored automatically.

## The local API server

**Settings ▸ General ▸ Local API server** exposes your models on `127.0.0.1` (default port
8337) for other programs on the same Mac — an OpenAI-shaped `POST /v1/chat/completions`,
`GET /v1/models`, and `GET /health`. A request with no `model` (or one Vision doesn't know) gets whatever the
main model currently is: change the model in the app and the next request follows. A request whose `model` names a
route you've set up — by route name, model id or route id — gets that route, and `GET /v1/models` lists them all,
main model first. User messages may carry images as `image_url` parts with `data:` URLs. The socket is bound to
loopback only.

## Daemon mode

Closing the window doesn't quit the app: the task queue, automations, background agents, and the
API server keep working (Settings ▸ General can turn this off). The brain in the menu bar (filled while
anything works) opens the launcher below and brings the window back; so does clicking the dock icon.
Unsent prompts are saved to disk as soon as you pause typing, so even a force-quit loses next to nothing.

### The menu-bar launcher

Click the brain for a small panel: type a task and **Return** starts an agent, **⌘Return** starts it as a
`/goal`. It runs in its own new chat, in the background — the window stays where it was, and nothing comes
forward. Pick **Chat**, **Code** or **Agent** and one of the recent projects (it opens on the window's mode and
project; **No project** is a plain chat). Under it are the agents working now — the same rows as the sidebar's
Active Agents, a click opens the chat, the stop button stops it, Stop All stops everything — then the task
queue with Start or Stop, and Open Vision, Settings and Quit. When dictation is set up, a mic in the prompt
field types for you. Closed, the panel does nothing: the list only follows the chats while it is open.

### Siri and Shortcuts

Vision's actions are in Shortcuts and Spotlight, and Siri knows them without any setup: "Start an agent in
Vision", "Start an agent on *website* in Vision", "Run a goal in Vision", "What is Vision working on",
"Stop all agents in Vision", "Show Vision". **Start Agent** asks for the task and takes an optional project
(one of the recent ones) and mode; it starts the agent in the background and answers "Started ‘fix the
tests’ on vision in Vision." **Run Goal** does the same as a `/goal`. **Show Active Agents** says what is
working, **Stop All Agents** stops it, **Open Vision** brings the window back. Vision opens to answer if it
isn't running.

An agent started this way only gets its prompt: everything it then does goes through the permission preset
new chats start with, just as if you had typed it. A slash command other than `/goal` isn't accepted from
outside, and a project has to be one of the recent ones.

Siri and Shortcuts find these actions through `Metadata.appintents` in the app's Resources. Xcode makes it;
SwiftPM doesn't, so `bundle.sh` does: it collects the constant values the compiler writes for the intents
(Swift Build, SwiftPM's default build system, writes them anyway; with the native one it asks with
`-emit-const-values`) and runs Xcode's `appintentsmetadataprocessor`. It checks the result lists the actions,
and only warns if Xcode's tool isn't there — the app then works without the Siri actions.

**vision:// links** work whatever happens to the metadata, from a Shortcuts **Open URL** action (so "Hey Siri,
*that shortcut's name*"), a script, or a link:

```
vision://agent?prompt=fix%20the%20tests&project=vision&mode=code    start an agent (mode: chat, code, agent)
vision://goal?text=ship%20the%20release&project=website              start a /goal
vision://agents                                                      the window, with Active Agents unfolded
vision://                                                            the window
```

`project` is a recent project's folder name or path; without one, code mode uses the open project. Links
from Shortcuts and Siri start straight away; any other app — a browser, where a web page could open one —
gets a confirmation showing the task and where it would run.

## Guardian

**Settings ▸ Models ▸ Guardian** signs in (email + password, TOTP 2FA supported) and every model
the account may use becomes an ordinary route — coexisting with a local DGX Spark and Bedrock:
either can lead while the other takes subagent work, and selecting a Spark model never disturbs the
Guardian selection. The token lives in the Keychain, never in the preferences file.

### Guardian's local models and people

Signed in under **Settings ▸ Guardian**, every model the account may use becomes a route, and **local models**
(Orbital, and any AI host added later) appear under their host's name. A local model Guardian's OpenAI-shaped
proxy lists runs this app's tools like any other route; one it doesn't list runs through Guardian's chat, so it
can talk but won't edit files, and can't take subagent work.

**Send to Guardian** (the paper plane, or **+**) sends a whole chat plus any files, with a directive, to a
person, an AI Coders project, a column on a project's delivery board, or a Kanban column. The text goes through
the shield by default; files can't be checked. Uploads are limited to 50 MB per file. Delivery board cards don't
hold attachments, so files arrive there as links.

## Skills

A skill is packaged instructions the agent loads when a task matches: a folder with a `SKILL.md`
(frontmatter `name` + `description` saying *when* to use it, then Markdown) and optional bundled files.
The format is shared by Claude Code, Cursor and the Agent Skills convention, so Vision **reads their
folders in place** and can **import from and export to** any of them.

| Read in place | Where |
|---|---|
| Vision | `<project>/.vision/skills`, `~/Library/Application Support/Vision/skills` |
| Agent Skills / Qwen Code | `.agents/skills`, `~/.agents/skills`, `.qwen/skills` |
| Claude Code | `.claude/skills`, `.claude/commands/*.md` (slash commands), `.claude/rules/*.md`, and the `~/.claude` equivalents |
| Cursor | `.cursor/skills`, `.cursor/rules/*.mdc` (`alwaysApply`, `globs`, `description`), `~/.cursor/skills`; `.cursorrules` is loaded as project instructions |

Same-named skills resolve by precedence (project Vision first, then the other project folders, then
yours); the loser is shown as *Overridden*. Rules with `alwaysApply` are always in the prompt;
rules with `globs` are offered with the files they apply to; Claude commands run when you type `/name`.

**In a chat** — the **Skills** button under the composer lists every skill with search. Tick the ones
this chat should use: their full instructions go into the prompt. Untick **Let the model choose
skills** to make it use only what you ticked; leave it on and the model sees each skill's description
and loads the right one itself (`use_skill`). `/skills` lists them, `/skill <name>` toggles one, and
`/<name> args` runs a skill or command directly (`$ARGUMENTS`, `$1`…`$9` are filled in).

**Settings ▸ Skills** manages them all: switch any skill on or off, edit your own (Claude/Cursor files
are copied into Vision before editing, so nothing of theirs is changed), move to Trash, and choose which
foreign layouts to read.

- **Generate.** *New ▸ Write with AI* (or `/skill new <what it should do>` in a chat, which can distil
  the conversation itself into a skill) has the model write a `SKILL.md`, which you review and edit.
  The agent can also propose a skill mid-task with `propose_skill`.
- **Approve.** Nothing generated or proposed is active until you approve it. Drafts wait under
  *Awaiting your approval* — review, edit, choose project or everywhere, then Approve or Reject. A
  linter flags a missing description, an over-long body, and anything that looks like a secret.
- **Import.** From a folder (a skills folder, `.claude`, `.cursor`, or a whole project), a `.zip`, a
  `.md`/`.mdc` file, or an https link (GitHub repository or `…/tree/<branch>/<folder>`). You see what
  was found — skills, rules, commands, `CLAUDE.md`/`AGENTS.md`/`.cursorrules` — tick what to import,
  and choose activate-now or send-to-review. Scripts are flagged and never run by importing;
  symlinks are never followed; archives with unsafe paths are refused; size limits apply.
- **Export.** As a zip or written into a folder, as portable skill folders, Claude Code
  (`.claude/skills`), Cursor (`.cursor/rules/*.mdc`, skills with files as `.cursor/skills`), Agent
  Skills, or Vision's layout.

## Plugins

A plugin is a JSON manifest that declares extra tools backed by shell commands. No compilation, no
process protocol — drop a file in `~/Library/Application Support/Vision/plugins/` or
`<project>/.vision/plugins/` and hit Reload in **Settings ▸ Plugins**.

```json
{
  "name": "swift",
  "description": "Swift package helpers",
  "tools": [
    {
      "name": "swift_test",
      "description": "Run the package test suite. Use after changing code.",
      "parameters": {"type": "object", "properties": {"filter": {"type": "string"}}},
      "command": "swift test --filter ${filter}",
      "requiresApproval": false
    }
  ]
}
```

`${key}` interpolates an argument, shell-quoted, so a value containing spaces or `;` cannot break out
of its position. `requiresApproval` defaults to **true** — a plugin runs arbitrary shell, and silence
is the wrong default. A plugin tool may not shadow a built-in.

## Integrations

**Settings ▸ Integrations** holds your own keys for services the agent can use besides its model:

| Integration | What the agent gets | Key |
|---|---|---|
| **ElevenLabs** | `elevenlabs_speech`: speech saved as an `.mp3` in the project; and Read Aloud can use an ElevenLabs voice | [elevenlabs.io ▸ API keys](https://elevenlabs.io/app/developers/api-keys) |
| **Meshy** | `meshy_generate_3d`: a 3D model from a prompt or a picture (a project file or an https URL), saved in the project | [meshy.ai ▸ API keys](https://www.meshy.ai/developers/keys) (Pro plan or higher) |

Paste a key, **Save**, and it's tested at once against the service's cheapest call: ElevenLabs answers with your
plan and the characters left this month, Meshy with your credits (a free call). **Test** asks again, **Remove**
deletes it. Keys live in the Keychain, show as their last four characters, and are never put in front of the
model — the agent gets the tool, which reads the key when it runs and sends it only to its own service (Meshy's
finished model downloads from a signed link, without it). Each tool is offered only while its key is saved, and
the sensitive-data shield masks the keys should one turn up in a chat.

Both write into the project like `write_file` does: inside it without asking, outside it (or in Plan mode) they
ask. Meshy spends credits on every model — about 30 for a textured one, 20 without texture — so outside **Full
access** each new model asks first and says what it costs; Plan mode makes none. Meshy takes a couple of
minutes: the tool waits (ten minutes by default, up to 25), reports the progress it saw, and downloads `.glb`
by default. If the wait runs out it says so with the task id, and calling again with `task_id` picks the same
model up without paying twice. It uses Meshy's API v2 in one call (the older preview-and-refine steps stop
working in March 2027).

## Permissions

The shield in the toolbar (or Settings ▸ General) sets the preset for every chat at once, the ones already open
included, and new chats start with it. Under **Full access** nothing asks, ever: shell commands, writes anywhere,
plugin commands, phones and simulators, model-server changes, paid integrations (ElevenLabs, Meshy), browser
actions and "ask first" vault credentials all go ahead, in the chat and in every subagent it starts. Switching a
chat to Full access while a question is waiting answers it yes. Credentials marked **Never** in the vault stay
off-limits.

| Preset | Files | Shell |
|---|---|---|
| **Workspace write** | reads anywhere; writes inside the project proceed, outside it asks | mutating commands ask |
| **Plan only** | reads anywhere; every write asks | every command asks, and the agent is told to produce a plan |
| **Full access** | writes anywhere without asking | runs without asking; no other tool asks either |

A gate appears inline above the composer with the exact path or command. Its buttons stay on the first line and
a long command or script shows its first few lines, with **Show all** opening the rest in a scroll view of its own,
so a long script never pushes the question off the bottom of the window. **Full access** on the card switches every
chat to Full access and answers the question yes. Denying it writes the
refusal into the transcript as the tool's *result*, along with an instruction not to retry — without
that, models generally attempt the same write three more times.

## Usage limits (Kimi Code's five-hour window)

A provider that says its usage allowance is spent — Kimi Code's *“You've reached your 5-hour usage limit. Your quota
will reset when the current 5-hour window ends.”*, its weekly (7-day) limit, a coding plan's *“usage limit reached,
resets at …”* — doesn't end the turn. The chat pauses with a countdown (“Paused: the 5-hour usage limit is used up —
checking again in 4m 59s”), waits, and picks up exactly where it stopped once the window resets, also in a `/goal` or
a queue task. When the reply names a reset time (a `reset_at` field, a date, “resets in 3h 12m”) the wait runs to it,
even hours out; Kimi names none, so a five-hour window is checked every five minutes (a weekly one every thirty),
and a refused check costs nothing. Kimi sends some of these as a 403, which counts too. The wait runs by the wall
clock, so a Mac that slept through part of it tries again as soon as the reset has passed. **Settings ▸ General ▸
Usage limits** turns it off (the turn then ends at the first refusal).

## Keep computer awake

Vision always keeps the Mac from idle-sleeping while an agent works. **Keep computer awake** (the cup in the toolbar,
**Settings ▸ General ▸ Power**, or `/awake on`) keeps it up whether or not anything is running, until you turn it off
(`/awake off`); **Keep the display on too** (`/awake display`) stops the screen sleeping as well. It is a power
assertion, like `caffeinate`: closing the lid of a Mac on battery still sleeps it.

## Knowledge packs (teaching your private models)

A **knowledge pack** is what you want your own models to know (facts) and how you want them to answer
(behaviours), kept as plain JSON files in `~/KnowledgePacks/<pack>/` — the same folder
[Periscope](https://github.com/gnubyte/periscope) reads, tests models against, and trains into their weights. The
pack is the asset; a model's weights are a cache of it, so when a model ages or a better one comes out the pack
carries over and is compiled into the new one.

- **Teach This Answer to My Models** (right-click a reply) adds the answer, with the conversation it answered, to the
  default pack as a behaviour. Marking an answer right for Periscope does the same (Settings can turn that off).
- `/teach <fact>` adds a confirmed fact. A bare `/teach` has the chat's model — use your biggest one — go back over
  the conversation and propose the facts and accepted answers worth keeping (`knowledge_add`, unconfirmed).
- **Knowledge Packs (⇧⌘J)** lists the packs; proposed facts wait there until you confirm or reject them. `/packs`
  lists them in the chat, `/packs new <name>` makes one, `/packs use <name>` picks the default.
- **Every chat knows them now:** each message gets the confirmed facts that match it ("From your knowledge packs…"),
  whatever the model, before anything is trained.
- **The model can do the work:** `knowledge_search` and `knowledge_add` read and grow packs; when Periscope is
  running (it announces itself in `~/.periscope/engine.json`) the `periscope` tool lets the model build tests, score
  a model against a pack, train and try strands, freeze parts and export a model — asking first before changing
  weights, unless the chat has Full access.
- **Your big model as Periscope's teacher:** the Local API server (Settings ▸ General) now serves every route you've
  set up, by route name or model id (`GET /v1/models` lists them; images go through as `image_url` data URLs), so
  Periscope can call e.g. a frontier model through Vision to read PDFs, extract facts and write tests while the pack
  is compiled into a small private model.

### Model Workshop: your own version of a model, from its file

`/workshop ~/models/my-model.gguf` (or just ask: "teach my Qwen modern Godot") runs the built-in **model-workshop**
skill. The agent walks you through it with Periscope, one step at a time, showing the exact call or
`python -m periscope.packs …` command for each step so you can repeat it yourself:

1. **Inspect the file.** It tells you how Periscope can train this model on your Mac, or why it can't: small ones
   straight into a new GGUF, large ones (Qwen4 35B-A3B, GLM-5.3-Flash and others of their size) as a small adapter
   that llama.cpp loads next to the file you have. A large model is read piece by piece, so it may be larger than your
   memory. This needs a Periscope newer than 0.2.0; with an older one large models get retrieval only.
2. **Fill a pack:** your accepted answers, Godot 4.8's official docs (`seed-godot-docs`), and books you own (EPUB,
   PDF or photos of print pages). Book packs are marked `personal-copy` and won't export without force,
   DRM-protected books are refused, and pages are read by a local model unless you agree otherwise.
3. **Let Godot judge:** Periscope parse-checks every code sample, and for camera/WASD/direction tasks it runs
   candidate scripts in Godot headless and keeps only the ones that pass.
4. **Plan, build, report:** it trains the packs into one strand, scores base against compiled on held-out questions,
   and promotes to a new GGUF only if the verdict says it helped. When a newer base model comes out, **rebuild** the
   same recipe on it.
5. **Other machines (Qwen4, GLM-5.3-Flash)**, when you want your Mac free or it would take too long: Periscope exports
   the packs as training data and writes a recipe folder with the training script and plain steps. Qwen4 trains on your DGX Spark with Unsloth on the GGUF you serve
   (a 16-bit LoRA needs about 130 GB, so that route needs a rented H200 or 2x H100). GLM-5.3-Flash trains on rented
   GPUs (Hugging Face Jobs, a box you rent over SSH, or Together/Fireworks where they offer the model), then is merged
   and converted to EXL3 to serve on one Spark. `lora eval` judges your version against the stock model, Godot tasks
   included, and says keep or don't keep. Nothing uploads without consent that names the provider and each file, and
   packs from your books need a second opt-in. None of this has run on the real models, a Spark or a real cloud
   service yet: it was checked on tiny stand-in models.

The built-in **godot-4-gameplay** skill helps every model you chat with in the meantime. It holds Godot 4's direction
rules (-Z forward, 2D +Y down, camera-relative WASD, pitch clamp), starting scripts that passed Godot 4.8 headless, the
Godot 3 → 4 rename table, art/look settings, and `movement_check.gd`. That check presses each key with the camera
turned four ways and fails body-relative movement, so the agent proves the controls work before it says they do.

It also teaches the habits that make Godot code feel right: `delta` everywhere and `1.0 - exp(-k * delta)` instead of a
constant lerp weight, coyote time and jump buffering, variable jump height, camera smoothing and trauma shake, slopes,
one-way platforms, collision layer numbers vs bits, signals up / calls down, shared Resources, saves that keep their
types, state machines with hysteresis, cooldowns in seconds, and typed GDScript. `godot-habits.md` shows each as wrong
code, right code and why. New starting scripts (`platformer2d_feel.gd`, `follow_camera_3d.gd`, `screen_shake_2d.gd`,
`save_game.gd`) passed headless checks on Godot 4.8, and `framerate_check.gd` holds a key at 30, 60 and 144 physics ticks
and fails code that moves a different distance at each, such as a missing `delta` or a constant lerp weight. Through
Periscope, the workshop can also add the Godot manual's best practices, the official demo projects and a "Game feel &
3Cs" pack, lint and strictly check scripts, and run the **Godot benchmark**: how good is my model at Godot, and does
context fix it? (closed book vs rules vs retrieval, judged by Godot).

## Periscope (learning weights from what you accept)

[Periscope](https://github.com/gnubyte/periscope) opens a local model up: map it, trace it, edit its weights. With
**Settings ▸ General ▸ Periscope ▸ Record open-model chats** on (or `/periscope on`), every answer an open model gives
in Vision — the Spark, a local or LAN server, or a hosted open family (Qwen, Gemma, Llama, GLM, Kimi, DeepSeek,
MiniMax, gpt-oss…) — is saved with the conversation it answered and the point you accepted or corrected it. Closed
hosted models are never recorded.

How it reads you:

- **Your next message.** “thanks”, “perfect”, “lgtm”, 👍 accepts; “no…”, “that's not…”, “still broken” corrects (and
  the answer you then accept is linked to the one you corrected: a preference pair); going on to something else is
  a weak accept.
- **Explicitly.** Right-click a reply ▸ **Periscope: This Was Right / This Was Wrong**, or `/periscope accept [note]`
  and `/periscope reject <why>` for the last answer. A `/goal` that ends complete accepts its last answer.

Each chat is one file, `periscope-captures/<chat>.jsonl` in Vision's data folder (`/periscope export` shows it;
`/periscope folder <path>` moves them), one `periscope.trace/1` JSON object per turn: `messages` (what the model
saw), `steps` (its tool calls and results), `response`, `verdict` (accepted, corrected, unrated), `signal` (explicit,
followup, moved_on, goal_complete), `feedback` (your words), `accepted_at` and `correction_of`. Periscope's
**Strands** screen lists them, replays the accepted moments through the model with its hooks on to find where that
behaviour lives, and learns a weight change there that you can switch on, merge into the model, carry to another
model, or export to Ollama.

## Stopping

A running agent is reachable without opening its chat: **Active Agents** at the top of the sidebar
(every agent in every mode, each with its own stop, and Stop All), a stop button on the chat's own row, the toolbar, and **Session ▸ Stop Turn (⌘.)** /
**Stop All Agents (⇧⌘.)**. Running chats sort to the top of the sidebar.

## Talking to Guardian

Guardian (guardian.503cm.com) is the account side of the family — models, prompts, skills, chats and code, shared across your harnesses.

**Connect**: the wizard's *My Guardian account* choice, or Settings ▸ Guardian. Sign in with your Guardian email and password; Vision exchanges them for a session token (Keychain, not preferences) and lists the models your plan allows. The route behaves like any OpenAI-compatible server — primary, subagent, backup, thinking levels — with Guardian doing the proxying.

**What syncs**:

| | Direction | When |
|---|---|---|
| Prompt history | harness → Guardian | automatically, as you send prompts while signed in (deduplicated) |
| Prompt history | Guardian → harness | Settings ▸ Guardian browses the account's notebook |
| Skills | both ways | import the account's skills; deposit the project's `.vision/skills` |
| Chats | both ways | export all loaded chats; import the account's exported ones back |
| Code projects | harness → Guardian | upload the open project's text files to the account's private repo store — Guardian's own github-for-one, ready for the AI Coders module |

**Estimates across users**: the turn-phase ETA cache that Vision keeps per machine (`eta-cache.json`) has a multitenant big sibling in Guardian, which aggregates durations per task kind and scope across its users — the client sends nothing but the kind, the scope number and the wall-clock.

## Architecture

```
VisionHarnessCore/         the harness. No AppKit, no SwiftUI — headlessly testable.
  Engine.swift             the agent loop: stream → tool calls → results → repeat
  GenerationStats.swift    a turn's tokens, decode speed and timing (the reply footer)
  FileEdits.swift          which files a tool call created, edited or deleted, and by how many lines
  TranscriptStamp.swift    the local times under messages and beside chats
  Models.swift             provider-neutral wire shapes, provider profiles
  OpenAIClient.swift       SSE streaming against any /v1/chat/completions
  XMLToolCalls.swift       tool-call recovery for backends without function calling
  Tools.swift              executor protocol + registry
  FileTools.swift          read_file, write_file, edit, list_directory
  QwenTools.swift          glob, grep, read_many_files, exit_plan_mode
  CommandTools.swift       run_shell_command, web_fetch, todo_write
  WorkPlan.swift           the plan behind todo_write: reading a call, ticks, how a list is said and stored
  PlanKeeper.swift         a run and its plan: when the work has got ahead of it, and the reminder
  ClosingAsk.swift         what a run is asked once before it ends (steps left open, work not shown yet), and keeping
                           its reply
  GitWritten.swift         which new files git put there itself (a pull, a checkout), so they don't count as work
  WorkFiles.swift          the pictures and clips of a chat's work on disk: by chat, deleted with it, old takes cleared
  VisualWork.swift         whether there is something to look at, whether it moves, and how it is captured and kept
  RecordVideoTool.swift    record_video: what is recorded, the frames for the model, the clip for the chat
  ClipScript.swift         the keys and clicks played during a clip, as a timeline
  ScreenRecorder.swift     ScreenCaptureKit recording of a window or an area, and playing the timeline
  ClipWriter.swift         frames in, H.264 out
  ClipFrames.swift         a clip's length, first frame, frames in one picture, and whether anything moved
  AgentTool.swift          subagents (agent types, failover across servers) and delegate
  Fleet/                   AgentFleet (servers, leases, health), roster, agent definitions, delegate
  ProviderClients.swift    one factory: OpenAI-compatible routes, Guardian, and Amazon Bedrock
  Fleet/                   AgentFleet (servers, leases, health, private servers), roster, agent definitions, delegate,
                           who is changing which file
  ProviderClients.swift    one factory: OpenAI-compatible routes and Amazon Bedrock, with backups and the shield
  FailoverClient.swift     backups for the primary
  SensitiveData.swift      the shield's detectors: secrets, emails, phones, IDs and cards, IPs, your terms
  ShieldClient.swift       masking before a request goes out, restoring as the answer streams in
  RoutePrivacy.swift       which addresses are private by default
  CertificatePinning.swift SHA-256 certificate pins for self-signed servers
  SparkSwapper.swift       the Spark Swapper client: status, switching, installs, tokens, connection codes
  SwapperConnections.swift Swapper boxes, their Keychain secrets, signing in, /swap
  PlanCatalog.swift        the subscription plans: addresses, key pages, models, errors in plain words
  ChatPrompt.swift         the prompt and scratch folder of a chat without a project
  AWS/                     SigV4, event streams, the AWS CLI (run, sign in, install), Bedrock setup
  Bedrock/                 the Converse client, its request mapping and per-model table
  Guardian/                people, local models, uploads, AI Coders, boards, chat streaming
  Worktree/                a chat's own git worktree: create, status, merge, clean up, discard; "Use worktree" names
  AgentTools.swift         create_skill, schedule_task, list_scheduled_tasks, cancel_scheduled_task
  BackupImport.swift       restore a backup into this install
  Permissions.swift        presets, path containment (multi-root), shell gating
  Plugins.swift            JSON manifests → tools
  ProjectContext.swift     instruction files (incl. .INFRASTRUCTURE.md), memory, skills, prompts
  HarnessMemory.swift      the harness's own memory (app support) + save_memory/read_memory
  ChatTools.swift          list_chats / read_chat — peering into adjacent conversations
  GitSync.swift            fetch / ff-pull / push / rebase-or-report, fakeable git runner
  Automations.swift        schedules (cron/interval/once), the store, OpenClaw import/export
  APIServer.swift          the loopback OpenAI-shaped endpoint over the default model
  TaskQueue.swift          the durable work list (attachments + long prompts ride along)
  Compaction.swift         the summarizer, with a Key facts section the harness remembers
  VisionBudget.swift       pictures per request: roll-off, limits learned from the server, the attachment store
  AttachmentDigest.swift   attachments as a model server reads them: text inline, PDF text, scanned pages as pictures
  PromptHistory.swift      the durable prompt ledger, its sort orders and Markdown / CSV / JSON export
  PTY.swift                forkpty + a shell
  TerminalEmulator.swift   VT100/xterm-subset screen
  EditorBuffer.swift       open file, dirty tracking, external-change resolution
  Language.swift           lexical vocabulary per language
  Markdown.swift           block parser (SwiftUI only does inline)

VisionMacApp/              SwiftUI
  VisionMacApp.swift       @main, menus, the daemon (window-close stays up), menu-bar brain
  TrayLauncher.swift       the menu-bar launcher: start an agent or a /goal, the active agents, the queue
  SiriIntents.swift        Siri and Shortcuts: Start Agent, Run Goal, Show Active Agents, Stop All, Open
  URLCommands.swift        vision:// links, checked; who may start an agent without a confirmation
  AgentLauncher.swift      the one way in for all three: a new chat in the background, sent its prompt
  AppModel.swift           project + extra folders, modes, the automation tick, the API server
  AppTransport.swift       engine per session, events → timeline, git sync, drafts, auto-naming
  GuardianService.swift    Guardian sign-in → ordinary routes (token in the Keychain)
VisionMacApp/              SwiftUI
  VisionMacApp.swift       @main, menus, root split view, toolbar
  AppModel.swift           project, mode, sheets
  AppTransport.swift       engine per session, events → timeline, plugins, context
  AppTransport+NewChats.swift  new chats nobody used: what counts as used, and when they go
  PromptBox.swift          unsent text and cards: per chat, and per mode and project for new chats
  SessionVM.swift          one ordered timeline of messages, tool calls, and todos
  ConversationLog.swift    per-session JSON transcripts
  AutomationsView.swift    the calendar, the library, and the editor
  SetupWizard.swift        first-run configuration
  ModelRoutesSettings.swift  Settings › Models: the fleet card, a row per route, Guardian sign-in
  SubagentSettings.swift   where subagents run, in words; how many at once and their model, under a route
  ModelPicker.swift        the searchable model picker shared by toolbar and composer
  SidebarView.swift        New Chat, search, chats by project or by recency, Agent threads
  ChatBars.swift           the folder and worktree bars, the finish sheet, the archive browser
  AutoWorktreeSupport.swift  "Use worktree": the per-repository choice, "Creating worktree…", archive clean-up
  ChatArchive.swift        chats kept on disk after they leave the sidebar
  ChatNaming.swift         chat titles that keep up with the chat: when to ask, the request, reading the answer
  SendToGuardian.swift     send a chat to Guardian; the backup import sheet
  ModelRoutesSettings.swift  Settings ▸ AI Models: a row per route (on, primary, subagent, backup, private)
  SensitiveDataSettings.swift  Settings › AI Models › Sensitive data
  SwapperSettings.swift    Settings › Model Servers: the Swapper boxes
  SparkController.swift    the boxes: status, switching, installs, routes that follow
  PlanPanel.swift          the plan panel
  PlanStrip.swift          the line above the composer: the step the agent is on
  AppTransport+WorkPictures.swift  the picture or video after each iteration: what it may use, what counts, the card
  ClipViews.swift          a clip in the chat: its first frame, and the player it opens in
  ChatMeta.swift           message times, the turn footer, the changed-files panel and its diff popover
  Swapper/                 the "Connect my Spark Swapper" guide
  Plans/                   the subscription plan guide
  Bedrock/                 the Amazon Bedrock guide, its model picker and its backend
  ChatView.swift           transcript, gates, composer (drafts, throttled streaming markdown)
  CodeModeView.swift       tree | editor + terminal | agent
  CodeEditor.swift         NSTextView, line-number ruler
  TerminalView.swift       grid rendering, selection, key encoding
  FSWatcher.swift          FSEvents over the project
```

`VisionHarnessCore` has no UI dependency, so the whole harness is verifiable on its own:

```bash
swift test
```

1,257 tests: the engine loop (tool round-trips, denials, iteration budget, usage accounting,
cancellation), permission containment, the Qwen XML fallback, glob, markdown, plugin interpolation
and quoting, prompt assembly, editor-buffer conflict resolution, 34 over the terminal emulator, and 8
that spawn a real shell on a real pty and assert on what lands on the screen — plus the fleet (server
choice, failover, agent types, `delegate`), the AWS layer (SigV4 and Bedrock API keys against
botocore's own values, the event stream, the CLI runner driven through stand-in `aws` scripts, sign-in,
the installer), Amazon Bedrock (request mapping, streaming, every error path, the model catalog and
access checks), the Bedrock guide as a state machine over a scripted AWS, the Spark Swapper client
(connection codes, app tokens, installs) and its guide, certificate pinning, the subscription plans and
their guide, privacy by address, the shield's detectors and its masking and restoring (placeholders split
across streamed pieces, values with quotes and emoji inside tool calls, a value found once masked everywhere,
8,000 CSV rows in well under half a second), backups, sensitive tasks on
private servers, chats without a project, the first launch's move of the data folder, settings and
Keychain items from the app's old name (with a crash replayed after every step), the keyboard tool's key
codes against the system's own, and the app host against two fake model servers. Four live tests are
skipped unless pointed at a real server.

## Status

Verified on macOS 14+ / Apple Silicon:

- Setup wizard, provider discovery against a live `/v1/models`, keychain round-trip
- Chat transcript with interleaved tool cards, markdown, tables, and streaming
- Code mode: tree, tabs, syntax highlighting, line numbers, status bar
- Integrated terminal against a real `zsh` — output, cwd, `stty size`, SIGWINCH on resize, exit
  status, and ANSI colour, each asserted by a test
- Live reload and the unsaved-edits conflict path
- Permission gates, denial recorded as a tool result

### Known gaps

- **The terminal is a subset, not a full VT.** Shells, build logs, `git`, and `less` are fine; a
  full-screen curses app that relies on mouse reporting or sixel is not.
- **Amazon Bedrock and the multi-server fleet are covered by tests against fakes** (a scripted AWS CLI,
  stubbed HTTP, two fake model servers); the first run against real AWS and a second real Spark is yours.
- **Spark model switching (`/swap`) drives one Spark** — the one set up in Settings ▸ Spark. A second Spark
  is used through its own route and whatever model it is serving.
- **Amazon Bedrock, the multi-server fleet, backups and the subscription plans are covered by tests
  against fakes** (a scripted AWS CLI, stubbed HTTP, fake model servers); the Swapper client was also run
  against a local Swapper 2.0 demo. The first run against real AWS, a real plan, and a real second box is
  yours.
- **The shield masks what it recognises** — the patterns above and your own terms — not every name or
  detail in a conversation. Describe tasks for a model that isn't private in general terms, as the agent
  is told to.
- **Recording a real window, simulator or phone** is not covered by the tests: they write clips from drawn frames
  and use stand-ins for `simctl` and `adb`, since the test machine may not record its screen.
- **Staying on task and the screen changes are tested with scripted model replies**, not yet measured against
  a live model driving a real desktop: how far they lift a given model is yours to see.
- **Reasoning is shown live but not kept** in the transcript once the answer arrives. Servers
  without a reasoning parser leave `<think>` text inline in the answer.
- **Search across sessions is not implemented.** Transcripts are plain JSON under
  `~/Library/Application Support/Vision/conversations/`, so `grep` works in the meantime.
