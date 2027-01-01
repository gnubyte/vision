## Download

- **`Vision.dmg`** — Vision for Mac. Open it and drag **Vision** into
  **Applications**.
- **`Vision.ipa`** — Vision for iPhone and iPad, unsigned. Install it with a
  sideloading tool that signs it with your own Apple ID (AltStore, Sideloadly).

The Mac app is ad-hoc-signed, not notarized, for Apple Silicon (arm64), macOS
14+. macOS blocks its first launch. To open it:

- **macOS 15 or later:** click **Done**. Open **System Settings ▸ Privacy &
  Security**, scroll down to **Security**, click **Open Anyway** next to the
  line about Vision, and confirm.
- **macOS 14:** right-click Vision in **Applications** and choose **Open**.
- **Any version:** run this in Terminal, then open Vision as usual:

```bash
xattr -d com.apple.quarantine /Applications/Vision.app
```

## What's new in 0.30.0 — echo-safe Wanda calls in Code chats

- **Wanda no longer hears itself as you.** Local speech registers its actual PCM playback signal, and Vision compares microphone audio against it across speaker delay, volume, and room distortion. Confirmed echo becomes equal-duration silence before tinyASR, with sustained independent speech still allowed to interrupt. The decision is latched before each audio push, natural playback completion flushes only that echo session, and delayed checkpoints plus small ASR misrecognitions cannot start a feedback loop.
- **Start a Wanda call in the current Code chat.** The phone button beside the composer opens a hands-free conversation in the same project chat—not Wanda's separate session. Voice prompts use the chat's history, folder, model route, permissions, and tools; running turns accept steering exactly like typed messages. Hear concise replies and rate-limited tool progress while it works.
- **Call controls stay clear.** Use **Mute Mic** without stopping model work or playback, **End Call** to release audio, or switch chats/modes to end it safely. Synthesis time is not treated as audible playback, and pending checkpoints cannot send into a deleted or previous chat.
- **Verified on this MacBook's real speakers.** Self-playback creates no model request, independent speech creates the correct interruption, and delayed replies do not loop. New PCM, lifecycle, transport, and UI regressions join the full Mac/core test suite.

## What's new in 0.29.1 — whole-app freeze hotfix

- **Speech can no longer freeze Vision.** Pocket request writes and cancellation now use an ordered background writer, so spoken progress, replacement replies, and Stop remain responsive even if the helper's pipe stalls. A per-cancellation watchdog restarts a stuck helper without killing newer speech.
- **Cancellation stays correctly ordered.** A paused request, its cancellation, and the next utterance cannot overtake one another. Regression tests cover stalled pipes, watchdog recovery, and paused submission races.
- **Startup avoids AppKit event-tap work during model initialization.** Wanda's keyboard monitors now install after the root view launches, with no eager modifier-state read.

## What's new in 0.29.0 — Wanda controls the conversation your way

- **Less noise, fewer cut-off requests.** Neural end-of-turn now requires sustained audio quiet, with conservative fallbacks for noisy microphones and ASR revisions. Tiny noises and uncertain first words are much less likely to submit or interrupt work early.
- **Auto-run is genuinely full access.** Wanda no longer adds its own approval cards for observation, computer control, sensitive actions, writes, shell commands, processes, or unknown tools. **Confirm Each Step** and **Guide Only** retain their independent restrictions when you want them.
- **Choose how Wanda hears you.** Configure comma-separated wake phrases—including “hey Wanda” and “Jarvis”—and optionally require one before every request. **Mute Mic** drops audio before Apple Speech or tinyASR without stopping work; stale pre-mute checkpoints cannot submit after unmute. **Hold to Talk** (default **⌥Space**) captures while held and sends on release, with an on-screen equivalent and cancellation on focus loss.
- **Set your own microphone shortcuts.** Record hold-to-talk and mute bindings in **Settings ▸ General ▸ Voice ▸ Wanda conversation**. The default mute binding is **⌃⌥M**, and existing Vision menu shortcuts are protected from conflicts.
- **Hear the useful part, not a wall of text.** Wanda keeps the full response in the conversation but speaks a bounded, coherent summary. Optional, rate-limited progress updates announce meaningful checks, builds, screen observations, and completions without reading JSON, commands, or secrets aloud.
- **Choose a voice that fits.** Pocket TTS offers eight selectable local presets, with **Butler**, the original Jarvis-style assistant voice, as the automatic default—not an imitation of Paul Bettany. Voice and dictation choices remain yours after an explicit change.

## What's new in 0.28.0 — Wanda talks naturally and works locally

- **Have a real conversation with Wanda.** Choose **Wanda** (⌘5) and **Start Talking**. tinyASR keeps listening while your model works and Wanda speaks, so you can ask follow-ups and interrupt naturally. Audio-activity checkpoints submit your request after you stop talking, while current and recent-speech echo guards stop Wanda answering itself. Esc interrupts the active run and Stop clears anything queued.
- **Hear answers quickly with local neural voices.** **Settings ▸ General ▸ Voice** adds **Pocket TTS** with the original **Butler** assistant preset (not a Paul Bettany or Jarvis imitation), plus KittenTTS and NeuTTS options. Pocket and tinyASR run locally and offline, with short warm-speech requests and independent, immediately interruptible playback. The previous automatic Kitten/tinyASR selection upgrades to Pocket once it is ready; later voice choices are respected.
- **Use your best ready local model automatically.** Wanda probes only configured private local/LAN routes and pins its own preferred route, with Qwen4 35B-A3B and local Atomic Chat Qwen routes preferred. Loopback wins over LAN for the same model. This does not change your ordinary chats, install or switch models, or fall back to cloud through the local recommender; failover stays private.
- **See and stop computer control from any app.** The floating **Wanda Status** panel distinguishes listening, speaking, model work, and actual control, names the current tool/action, and offers **Open Vision**, **Interrupt**, and **Stop Listening**. App activation no longer depends on AppleScript Automation permission, requires an exact app/bundle match, and verifies the target really came to the foreground before input is sent.
- **Voice and playback reliability is substantially improved.** Fixed lost JSONL readiness messages, microphone conversion that delivered only silence or the first fraction of a second, transcript revisions that prevented submission, disconnected-player crashes, stale speech after interruption, and microphone starts that could survive Stop. Two-turn local Atomic Qwen conversations, real guarded clicks, and the complete 3,192-test suite are verified.

## What's new in 0.27.0 — Wanda, local voices, and work that keeps going

- **Talk to your Mac in Wanda.** Choose **Wanda** (⌘5), then **Start Talking** or
  ⇧⌘S. Wanda turns speech into text, uses your streaming chat model to see and
  control the computer, speaks its reply, and listens again. Every action stays
  visible; Esc interrupts, and Stop takes back control. Auto-run, Confirm Each
  Step, and Guide Only provide separate safety levels, with sensitive actions
  and terminal commands always subject to Wanda's own approval guard.
- **Run the whole voice loop locally.** **Settings ▸ General ▸ Voice** adds
  tinyASR streaming dictation, KittenTTS Nano's eight local English voices, and
  NeuTTS Mini 1's native Apple-silicon speech. Runtimes and pinned models install
  on demand under Vision's Application Support folder and inference is offline.
  NeuTTS's account-gated model needs terms acceptance and a Hugging Face READ
  token once. Apple dictation, System Voice, and ElevenLabs remain available.
- **Give improvement work a real finish time.** `/loopuntil 45m improve the
  tests` or `/loopuntil 6:30pm polish the app` keeps the agent reviewing,
  improving, and verifying until the deadline. A model saying it is done does
  not stop the loop; the deadline stops the active round, and ⌘. stops early.
- **Choose a model for one chat, not every chat.** The toolbar, composer, and
  Active Agents model pickers show your route nickname first and keep the server
  model id as secondary detail. Choices persist per chat and apply to the next
  turn without rerouting a running one after a failure. Settings ▸ AI Models
  still chooses the default primary, and **Duplicate** makes another model on
  the same provider easy to configure.
- **Agent folders are optional.** A new Agent thread (⌘3) no longer inherits the
  open Code project or requires a shared scratch folder. Add a project only when
  wanted. Chat, Code, and Agent restore their own selections and prompt drafts.
- **New Code chats use the project you actually selected.** Selecting a project
  header focuses its folder and file tree, so **New Chat** no longer starts in
  the previously focused project.

## What's new in 0.26.2 — text-only model servers no longer jam a goal run

- **A model server that takes no pictures no longer fails the run.** A server
  whose session is text-only (it answers a request carrying a picture with
  something like "The Splash session is text-only.") was refused every time a
  screenshot or attached picture went out — and a `/goal` run just kept
  retrying the same request until it gave up. Vision now reads that refusal as
  "this model takes no pictures": it drops the pictures from the request and
  carries on, remembers the limit for the route, tells the chat once, and from
  then the model works from text (pictures and screenshots become a note, and
  the model can be pointed back at them on disk).

## What's new in 0.26.1 — Active Agents keeps each chat's own model

- **An ongoing agent keeps the model it is running on.** Picking a model for
  one chat makes it the main model, and before this every other running chat
  was relabelled in the sidebar's **Active Agents** list with the new main
  model — the one its turn isn't on. Each running chat now shows the model its
  turn resolved at its start, in the list, the menu-bar launcher and Siri's
  "show active agents", even while the main model changes underneath it.
  `/compact` and `/skill new` runs show their model too.

## What's new in 0.26.0 — subagents on the model you already use, plans that keep up, and pictures of the work

**Allow subagents, per provider**

- **The primary can run its own subagents.** Every model in **Settings ▸ AI
  Models** has a **Subagent** switch, the primary included. With one provider,
  the chat hands out parts of a job and they run side by side, next to it,
  under the same address and key.
- **How many, and which model.** Under each model that allows subagents you
  set how many work at a time, and optionally another model of the same
  provider for them, a cheaper or faster one. The route's editor has the same
  in a **Subagents** section.
- **Off means off.** Your choice is remembered whichever model leads. When no
  model allows subagents, the chat isn't offered them at all. The card in
  Settings, the model menu and `/agents` say where subagents run, or that they
  are off and how to turn them on.
- **Nothing changes until you choose.** A model you never set this for behaves
  as before: the primary runs subagents, the others don't.

**Work that doesn't collide**

- **Agents name their files.** A file one agent is changing is refused to the
  others until it is done, in every chat that works in that folder. Subagents
  can't switch branches, stash or reset while others are at work in it.
- **`delegate` puts tasks in order.** Tasks that name the same file, or need
  another's result, run one after the other; the rest run side by side. The
  report lists the files each one changed.
- **A provider that says "slow down" is listened to.** It gets no new subagents
  until it has rested, then fewer at a time, building up again. The chat you are
  talking to is answered before its subagents, and chats share the places.
- **The bar above the composer** no longer says subagents wait for a server while
  they work on the only one there is.

**New chats and the prompt box**

- **A new chat you do nothing in goes away** when you leave it, and empty ones
  from before are cleared at launch. A chat with anything in it stays.
- **The prompt box keeps what you typed**, separately for each chat. In a new
  chat it is kept for the mode and project you are in, and waits in your next
  new chat there, after a relaunch too. It never shows up in another project.
- **Clear it in one click.** The eraser beside Send wipes the text, pictures,
  files and folders. **⌥⌘⌫** does the same, and **⌘Z** brings the text back.
- **Agent Mode to Automations works again.** ⌘4 from Agent Mode used to land in
  Chat or Code.

**See the work after each iteration**

- **The chat shows how it looks now.** When a message, or a round of a `/goal`,
  changed something you can see, a card under the reply shows it: "Screenshot
  of localhost:3000". If the agent hadn't looked at its work after the last
  change, it is asked to do so once before it finishes.
- **A video when it moves.** Games and animations are recorded for a few
  seconds instead.
- **Only pictures of the work.** A page from your Mac or your network, a window,
  a picture file, a simulator or a phone. Not a website it read up on, and not
  files that a `git pull` brought.
- **No new questions.** The agent uses only what the chat may do already. When
  a picture needs your permission, or the agent couldn't take one, the chat
  offers **Take Screenshot** or **Record Video** above the message box, now
  after ordinary messages too.
- **Your choice.** **Settings ▸ General ▸ Show the work after each iteration**:
  **Automatically**, **Ask** or **Off**. It replaces the switch for the offer
  after a goal; if you had that off, this is off. The pictures use the chat's
  model and can add a few steps, five minutes at most. **Stop** ends only that:
  the reply, or the finished goal, stays.
- **Kept with the chat,** and deleted with it. The oldest recordings that are on
  no card are cleared out once they fill 2 GB.
- **Opening a picture in the project** no longer asks to see your screen.

**Videos of what moves**

- **The agent can record a short video** of a game, an animation or a drag, and
  you play it in the chat. It opens in a popup, plays round and round, and has
  **Save…**. It is still there after a relaunch.
- **It plays while it records.** The agent can hold keys, click and drag during
  the clip, so a game is shown being played. If you switch to another app, the
  keys stop.
- **Windows, simulators, emulators and phones** can be recorded, up to 20
  seconds. A video or GIF the work made itself is shown too.
- **Permissions are as before.** Recording counts as looking at the screen, and
  keys and clicks as using the keyboard and mouse. Your model gets a few frames,
  never the video.

**A plan that keeps up**

- **Steps are ticked as they are done.** The agent marks the step it is on and
  ticks it once it is done and checked. Each tick leaves a line in the chat,
  such as "✓ Step 2 of 5: Add the option".
- **See where it is.** While it works, a line above the message box says "Step
  3 of 6" and what that is. Click it to open the plan.
- **No plan left half-finished by accident.** An agent that forgets its plan is
  reminded, and before a run ends it is asked once to settle the steps still
  open. It isn't asked when it has a question for you.
- **It says how it ended.** "All 6 steps done", or "Ended with 2 of 6 steps
  open". Vision never ticks a step for the agent.
- **The plan stays with the chat** after a relaunch, and "continue" goes on
  with it, also after a question in between. Saying "looks good, build it" to a
  plan counts too.

**Model Workshop**

- **It asks Periscope what a model can do** instead of going by a list. With a
  Periscope newer than 0.2.0, large models such as Qwen4 and GLM-5.3-Flash are
  trained on your Mac as a small adapter, and the workshop says how long that
  takes before it starts.

## Also new since 0.24.0 (0.25.0 was not released) — a picture of what a goal made, and chats that run until they're done

**See the result**

- **A finished goal offers a screenshot.** When a `/goal` or a queue task
  leaves something you can see (a page, an app, a game, a chart, a picture),
  the chat asks "Want to see the result?" above the message box. Click **Take
  Screenshot** and the agent opens the finished work, captures it and shows it
  in the chat. If a background agent makes the page only after the goal is
  done, the offer comes then.
- **Click the picture to enlarge it.** It opens in a popup, as large as the
  picture and your screen allow, with **Copy** and **Save…**. The pictures
  stay with the chat, at full size, after a relaunch.
- **Your click covers looking at the screen for that one turn.** Commands and
  the mouse follow the chat's permissions as always. The picture goes to the
  chat's model.
- **Turn it off** in **Settings ▸ General ▸ Offer a screenshot when a goal is
  done**.

**Chats run until they're done**

- **No turn cap.** A chat used to pause after 100 steps. Now it works until it
  is done, you press Stop, or an error ends it.
- **Set a cap if you want one** in **Settings ▸ General ▸ Cap how long a turn
  can run**, for example on a model you pay for by the token. It applies from
  your next message. Goals and queue tasks aren't held to it.
- **A chat that goes in circles stops.** The same failing call, or the same
  look at the same files, ends the turn after 30 repeats with nothing new in
  between (120 when the failure's numbers keep changing).
- **Background agents don't leave a chat waiting.** Without a cap, a chat
  carries on each time its agents finish, as long as they bring something new.
  With a cap, or when they bring nothing new, it does so three times in a row
  at most. On a plan for interactive use only (the Qwen Coding Plan and Token
  Plan) it asks you to reply instead.
- **Stop means stop.** When you stop a chat's turn, the chat waits for you:
  neither `/compact` nor a background agent's report starts it again.
- **It says when it stopped short.** If the model stops answering, or only
  says what it would do next, the chat tells you instead of looking finished.

**Fixes**

- **Long chats keep your request.** Compacting carries what you asked word for
  word (a very long request with its middle left out), also past "continue" and
  "go ahead".
- **Subagents that gave up say so.** One that stopped answering, or ran out of
  room before writing its report, is no longer reported as finished. Files a
  stopped subagent had already changed show up as changed.
- **A goal that asks you something waits for your answer**, also when its
  background agents finish. The question in the pause note keeps its question
  mark.
- **Chats no longer open blank** when their messages arrive just as you switch
  to them.

## What's new in 0.24.0 — teach your own models, a Model Workshop for Godot, and full access that never asks

**Permissions**

- **Full access never asks.** The shield in the toolbar, Settings ▸ General and
  the setup wizard now set the preset for every chat, the ones already open
  included. Before, only new chats got it. Under Full access no tool asks:
  shell commands, writes anywhere, plugins, phones and simulators, model-server
  changes, ElevenLabs and Meshy, the browser and "ask first" vault credentials
  all go ahead, in subagents too. Switching to Full access answers a question
  that is already waiting. Vault credentials marked **Never** stay off-limits.
- **A compact approval card.** Its buttons stay on the first line, and a long
  command shows only its first few lines. **Show all** opens the rest in a
  scroll view of its own, so a long script no longer pushes the question off
  the window. **Full access** on the card allows this one and switches every
  chat to Full access.

**Long runs**

- **Kimi Code's 5-hour limit is waited out.** When a provider says
  its usage window is used up (Kimi Code's 5-hour or weekly limit, or a coding
  plan's "usage limit reached"), the chat pauses with a countdown and carries
  on by itself once the window resets, in a `/goal` or a queue task too. If the
  reply names a reset time, Vision waits until then, even hours away.
  Otherwise it checks every 5 minutes (every 30 for a weekly limit). Turn it
  off in **Settings ▸ General ▸ Usage limits**.
- **Keep computer awake.** The cup in the toolbar, **Settings ▸ General ▸
  Power** or `/awake on` stops the Mac from idle-sleeping until you turn it
  off, whether or not an agent is working. `/awake display` keeps the screen on
  too. Closing the lid of a Mac on battery still sleeps it.
- **Stop ends everything a command started.** Cancelling git, stopping a
  background process and cancelling or timing out a shell command now stop
  what they started too. Before, a child that ignored the first signal, or one
  that was just starting, could keep running.

**Teach your own models**

- **Record open-model chats.** Turn on **Settings ▸ General ▸ Periscope ▸
  Record open-model chats for Periscope** (or `/periscope on`); it is off until
  you do. Each answer from an open model is saved with the conversation and
  whether you accepted or corrected it: your next message, a reply's
  right-click menu (**Periscope: This Was Right / This Was Wrong**), or
  `/periscope accept` and `/periscope reject`. Closed hosted models are never
  recorded. Periscope's **Strands** screen turns these into weight changes.
- **Knowledge packs.** A pack is what your own models should know (facts) and
  how they should answer (behaviours), kept as plain files in
  `~/KnowledgePacks`, the folder Periscope reads. **Teach This Answer to My
  Models** (right-click a reply) adds an answer. So does marking an answer
  right for Periscope (**Periscope: This Was Right** or `/periscope accept`);
  **Settings ▸ General ▸ Knowledge packs** turns that off. `/teach <fact>` adds a fact,
  and a bare `/teach` has the chat's model propose facts from the chat.
  **Knowledge Packs (⇧⌘J)** is where you confirm or reject them. `/packs`
  lists, makes and picks packs.
- **Every chat uses your packs now.** Each message gets the confirmed facts
  that match it, whatever the model, before anything is trained. **Settings ▸
  General ▸ Knowledge packs** turns it off.
- **The local API server is a gateway.** It serves every model you've set up,
  by route name or model id, and `GET /v1/models` lists them all, main model
  first. A request with no model still gets the main model. Pictures go
  through as `image_url` data URLs, so Periscope can have a big vision model
  read PDFs, pull out facts and write tests through Vision while it trains a
  small private one.
- **The agent can do the work.** New tools: `knowledge_search`,
  `knowledge_add` and `periscope`, which drives a running Periscope (build
  tests, score a model against a pack, train, export). Changing weights asks
  first unless the chat has Full access.

**Model Workshop and Godot**

- **Model Workshop.** `/workshop ~/models/my-model.gguf`, or **Make My Own
  Model…** in Knowledge Packs, walks you from a model file to your own version
  of it with Periscope, one step at a time: inspect the file, fill packs (Godot
  4.8's docs, books you own, your accepted answers), let Godot check the code,
  build, and keep the result only if the verdict says it helped. It can also run
  the Godot benchmark: closed book vs rules vs retrieval, judged by Godot.
  Books with DRM are refused, and book pages are read by a local model unless
  you agree otherwise.
- **Private LoRA and cloud training.** For Qwen4 and GLM-5.3-Flash, which
  Periscope's own trainer can't open, the workshop guides you through the
  private LoRA path: Qwen4 on your DGX Spark, GLM-5.3-Flash on rented GPUs.
  Before anything uploads to a cloud provider, Vision asks you and quotes
  Periscope's own plan word for word. Text from your books needs a second,
  separate yes. Under Full access these questions are answered yes, so the
  agent is told to get your yes in the chat first. Vision never handles
  provider keys: you add them in Periscope. None of this has run on the real
  models, a Spark or a real cloud service yet; it was checked on small
  stand-ins.
- **Godot 4 gameplay skill**, built in for every model. It knows the direction
  rules models get wrong (-Z is forward, 2D +Y is down, camera-relative WASD),
  has starting scripts for third-person, first-person, top-down and platformer
  games, and ships `movement_check.gd`, which presses each key with the camera
  turned four ways and fails body-relative movement. Every script was run on
  Godot 4.8.
- **Godot habits.** The same skill teaches the habits that make Godot code
  right: `delta` everywhere, smoothing that is the same at any frame rate,
  coyote time and jump buffering, camera smoothing and shake, saves that keep
  their types, typed GDScript and more (`godot-habits.md`). New starting
  scripts cover platformer feel, a follow camera, screen shake and saving, and
  `framerate_check.gd` fails code that moves a different distance at 30, 60
  and 144 physics ticks.
- **Game-feel skill**, built in: the numbers that matter (coyote time, jump
  buffer, camera smoothing, shake, hit-stop, field of view), Godot 4 code, what
  Godot can prove and what only a playtest can judge, and how to review a game.

## What's new in 0.23.2 — chats open straight away from any mode

- **A chat from another mode opens in one step.** Opening a chat from Active
  Agents, the queue's "Open chat" or the archive takes you straight to the mode
  it belongs to. Before, Vision first opened another chat from that mode, which
  could push the one you wanted out of memory so it had to load again from disk.
  Going to Agent mode this way also no longer leaves an empty "Agent" thread.
- **No more blank screens after a mode switch.** An agent thread opened from
  Chat mode, or a chat opened from Agent mode, now moves to the mode that can
  show it instead of showing an empty "Vision" or "Agent" screen.

## What's new in 0.23.1 — a steady chat while the agent works

- **No more jitter as the chat moves down.** A reply's time and read-aloud
  button float over its corner when you point at it, instead of adding a line
  and pushing everything below it down. The "Working…" line stays put for the
  whole run and says "Writing…" while a reply comes in, rather than vanishing
  and coming back. The thinking preview keeps its three lines from the start.
- **The plan card is back to Automatic by default.** Questions and small tasks
  are simply answered, and the plan card appears when the agent lays out steps.

## What's new in 0.23.0 — chats that read like a conversation, "how's it going?" mid-run, fifteen themes, and steadier long runs

**Chats**

- **A conversation, not a ceremony.** A question or a small task is just
  answered. The plan card shows up only when the agent lays out real steps, or
  for a goal or a queue task.
- **Quieter tool calls.** Finished calls fold into one grey line, like "Ran 2
  commands, edited 3 files ›". Click it to see each call, and open a call to see
  its output. The to-do list is a single line too.
- **Less clutter.** A message's footer shows when you hover over it, and the
  thinking line shows how long the run has gone.

**Ask how it's going**

- **The message box stays open while the agent works.** Ask "how's it going?"
  and a short answer appears right under your question, from what the run has
  done so far. The agent keeps working below it.
- **Changes still reach the agent.** A message that changes the work goes to the
  agent at its next step, as before.

**Themes**

- **Fifteen colour themes**, from calm to unhinged: Vision, Paper, Graphite,
  Fjord, Dune, Evergreen, Abyss, Nightshade, Mint Soda, Ember, Bubblegum,
  Neon Sunset, Phosphor, Acid and Vapor.
- **Settings › Themes** shows each one with a preview.
- **Color Theme… (⌃⌘T)** opens a quick picker. The arrow keys preview a theme,
  Return keeps it and Esc goes back.
- Code stays monospaced in every theme.

**Long runs hold up**

- **Twenty chats at once.** Model requests share their connections and rate
  limits. A stalled reply is noticed, and a per-minute limit is no longer taken
  for a used-up quota.
- **Long chats stay quick.** A chat opens at its latest page and loads earlier
  messages as you scroll up, keeping your place. Chat logs write in the
  background, and long output is stored once.
- **Stop means stop.** Stop and the tool watchdog end a tool call even when the
  tool ignores them. Force Stop is there for the stubborn ones. Stop no longer
  kills git part-way through a rebase, merge or commit.
- **Fewer leaks and stuck threads.** Helper programs, terminals and the local API
  server let go of what they hold when they finish. Messages you sent to a busy
  agent are kept across a quit, and a quit asks first while work is running.

## What's new in 0.22.1 — DeepSeek, up-to-date plans, ElevenLabs and Meshy, chats that name themselves

**Model providers**

- **DeepSeek.** The plan guide has DeepSeek's own pay-as-you-go API — V4 Pro and
  V4.1 Flash, both with a 1M context. DeepSeek sells no subscription or coding
  plan, and the guide says so; the API costs half off-peak.
- **DeepSeek, Kimi, Moonshot, Z.ai and Fireworks get their reasoning back.** Each
  turn's thinking still shows under **Thinking…**, and now goes back with the
  turns that follow, as these services ask (DeepSeek refuses a tool call without
  it). Their thinking menus use each service's own words: DeepSeek's Off turns
  thinking off, Kimi K3.1 Pro always thinks, and Fireworks tops out at `high`.
- **The plans are up to date.** GLM-5.4 leads Z.ai's plan and API, and a China
  Coding Plan key comes from the Coding Plan page. K3.1 Pro leads Kimi Code and
  the Moonshot API (Kimi Code's k3 models and Moonshot's K2 models retire this month), and
  Moonshot's keys come from platform.kimi.ai. The Qwen Coding Plan lists only the
  models it supports today, and Fireworks adds Kimi K3.1 Pro and DeepSeek V4.1
  Flash and drops gpt-oss-120b.
- **Routes on retired models keep working.** A saved route on a model its service
  has retired — Kimi Code's k3 and k3-256k (retiring December 18), Moonshot's
  K2, the Qwen Coding Plan's qwen3-coder models, Fireworks' gpt-oss-120b — moves
  to its replacement when Vision opens, and keeps its key and its place as the
  main model.
- **Qwen Token Plan.** Alibaba's newer credit-based plan joins the guide. Like
  the Coding Plan it is for interactive use only.
- **The GLM Coding Plan's terms, plainly.** Z.ai limits the plan to the coding
  tools it names, and Vision isn't one of them; the guide says so and points to
  the Z.ai API, which works with any app. A Fireworks Fire Pass key pasted where
  an API key belongs gets a hint.

**Chats**

- **Chat names keep up with the chat.** The chat's own model names it from its
  first reply, then renames it when the work has clearly moved on — after a
  turn that changed files or finished a goal or its plan, or every few turns —
  and keeps the name otherwise. A title you typed is never changed, across
  relaunches too; **Rename with AI** in the sidebar names a chat now. **Settings
  ▸ General ▸ Chats ▸ Name chats**: Off, From the first reply, or Keep up with
  the chat (the default).

**Integrations: ElevenLabs and Meshy**

- **Settings ▸ Integrations** keeps your own ElevenLabs and Meshy API keys in the
  Keychain. Saving a key tests it at once (ElevenLabs shows your plan and
  characters left, Meshy your credits); **Test** and **Remove** are beside it.
  Keys show only as their last four characters and never reach the model.
- **Read Aloud in an ElevenLabs voice.** Settings ▸ General ▸ Voice ▸ **Voice:
  System / ElevenLabs**, with a picker of your account's voices and a model
  choice. Stopping works as before and cancels a request on its way; if
  ElevenLabs fails, the system voice reads it and a notice says why.
- **`elevenlabs_speech`**: with a key saved, the agent can turn text into an
  `.mp3` in the project, in your chosen voice or one it names.
- **`meshy_generate_3d`**: with a key saved, the agent can make a 3D model from
  a prompt or a picture and save it to the project (`.glb` by default; `.fbx`,
  `.obj`, `.usdz`, `.stl`, `.3mf`). It costs Meshy credits, so it asks first
  (saying roughly how many) unless the chat has full access, and makes nothing
  in Plan mode. It waits for Meshy with progress, and a model that takes longer
  can be picked up again by its task id without paying twice.

## What's new in 0.22.0 — voice, Siri, every agent at a glance, a smoother app, and a new face

- **A new logo.** The skull is Vision's icon on the Mac and on iPhone.
- **Every agent at a glance.** **Active Agents** in the sidebar, in every mode,
  lists what is working — chats, code agents, agent threads, the queue and
  automations, subagents and background jobs — with the model, what it is doing
  and how long it has run. Click one to open it, stop one, or Stop All.
- **Talk to it.** **⇧⌘S** (Edit ▸ Start Voice Input, or the mic beside +) types
  what you say into the prompt as you speak; ⇧⌘S again or Esc stops. Optional:
  send when you stop talking, or end with "send it". Replies can be read aloud —
  the speaker under a reply, or **Settings ▸ General ▸ Voice ▸ Read replies
  aloud**.
- **Siri, Shortcuts and the menu bar.** "Start an agent in Vision", "Run a goal
  in Vision", "What is Vision working on", "Stop all agents in Vision".
  `vision://agent?prompt=…` links start agents from a Shortcut (a link from
  anywhere else asks first). The menu-bar brain opens a launcher: type a task,
  pick the project and mode, ↩ to start it, ⌘↩ to start it as a goal.
- **Use worktree, like Claude Code.** Tick **Use worktree** above a new code
  chat (remembered per repository) and each code chat gets its own branch and
  folder, named from your first message, so chats running side by side never
  touch the same files. **Auto-merge** merges it back when a turn finishes.
- **The chat follows the latest output** until you scroll away yourself, and
  picks it up again when you come back to the end or press **Jump to Latest**.
  New output, images loading or a panel opening never pull you down.
- **Smoother, especially with several agents running.** A chat working in the
  background no longer redraws the one you are reading; typing no longer
  redraws the transcript; streamed text arrives in ~30 batches a second, its
  Markdown parsed as it settles; big chats load off the main thread. Runs of
  finished tool calls fold into one line ("Used 9 tools · Read ×4"), one steady
  "working" row replaces the spinners, and the toolbar is shorter.
- **Attachments as cards.** Files sit above the prompt as cards with their type
  and size, pictures as thumbnails. A recalled prompt (⌃↑, Prompt History, a
  reopened draft) writes them out as `Attached image: /path` and
  `Attached file: /path` lines — still shown as thumbnails — and sending it
  again attaches them again. Right-click a picture to copy or save it; ⌘V and
  right-click Paste take pictures.
- **Times and speed.** Every prompt and reply shows its local time, and each
  turn ends with its output tokens, tok/s, time to first token and duration.
- **Changed files.** **⇧⌘E** opens a panel of every file the agent created,
  edited or deleted — for the latest prompt or the whole chat — with ± counts
  and the diff.
- **Fireworks AI and DigitalOcean** join the API plans (setup wizard and
  Settings ▸ AI Models ▸ Add), with models read live from `/models`.
  **Duplicate** copies a model setup, key included, and opens the copy to edit.
- **Keeper import.** The vault imports a Keeper JSON (or CSV) export, one-time
  codes included, and shows live 6-digit codes.
- **Pick a goal back up** with `/goal-resume`, and a **memory timeline** in
  Memory & Skills.
- **Re-request permissions** after a reinstall: **Settings ▸ Computer ▸
  Permissions** shows Screen Recording, Accessibility, Automation, Microphone
  and Speech Recognition, with **Reset & Re-request**.
- **Changed:** the Task Queue shortcut moved from ⇧⌘Q (macOS's Log Out) to
  ⇧⌘U, and the toolbar's Stop button went (⌘., the composer, the sidebar and
  Active Agents still stop a turn).

## What's new in 0.21.0 — talk to the agent while it works, browser tools, earlier prompts on a key, a new look

- **Send while the agent works.** ↩ while a turn runs sends into it: the agent
  reads the message at its next step (after the step it is on) and changes
  course. The bubble says "Sent while working — read at the agent's next step",
  then "Read by the agent". A message that arrives as the answer is being
  written keeps the turn going; one sent to a `/goal` outranks the round's
  verdict. If the turn ends by itself first, the message goes as the next
  prompt; after Stop it comes back to the box.
- **Earlier prompts on a key.** ⌃↑ / ⌃↓ (or ⌥⌘↑ / ⌥⌘↓) in the composer walk
  this chat's prompts, then the other chats', newest first. Past the newest,
  what you were typing comes back; typing over a recalled prompt keeps it.
  (macOS gives ⌃↑ / ⌃↓ to Mission Control by default — use ⌥⌘↑ / ⌥⌘↓, or turn
  those off in System Settings ▸ Keyboard ▸ Keyboard Shortcuts.)
- **A context meter.** The composer shows a ring, the percentage used and
  "41K / 256K"; amber from 70%, red from 90%. Its tooltip has the exact figures
  and where the window size came from. llama.cpp's served window (`n_ctx`) is
  read instead of the model's training length, and Qwen 4 models are known to
  be 256K.
- **A calmer look.** A warm palette and accent, a centred transcript, your
  messages in soft bubbles on the right, replies as plain text, and a large
  rounded composer with a round send button that becomes Stop. Code mode opens
  on the conversation; the tree (⌘B), editor (⌥⌘E) and terminal (⌃`) are a key
  away.
- **A VS Code layout** (⌥⌘L, the toolbar's layout button, or **View ▸ VS Code
  Layout**; remembered): activity bar, explorer, tabbed editor, terminal panel,
  the agent on the right, and a status bar with the folder, branch, Ln/Col,
  model and context.
- **The agent can use your browser.** Settings ▸ Harness ▸ "Let the agent use my
  browser" gives it the `browser_*` tools — navigate, read, click, type, fill
  forms, screenshot and more — in your own Ludworks Browser, signed into your
  sites. The agent works in its own tabs; you can watch or take over any time.
  Acting on a page asks once per site (plan mode asks every time).

## What's new in 0.20.0 — pictures that fit, plain answers, an optional editor, Vision for iPhone

- **Pictures roll off instead of sticking the chat.** A request carries at most
  the model's picture limit (8 by default). The newest capture and the pictures
  on your latest message travel; older ones roll off to disk with a note saying
  where they are, and the model can ask for one again. A server that takes fewer
  is asked again with fewer in the same turn, and the number is remembered.
- **PDFs and files work with local models.** A text file goes inline, a PDF as
  its text, a scanned PDF as pictures of its pages.
- **Questions are just answered.** The plan card and the plan panel appear only
  for planned work (a step list, a goal, a queue task). **Settings ▸ General ▸
  Planning**: Automatic, Always plan, or Just talk.
- **The editor is optional in code mode.** It shows while a file is open; the
  toolbar's editor button (⌥⌘E) hides or shows it. The plan and the task queue
  share the right edge.
- **Prompt history per chat** (⇧⌘H): sort by time or duration, copy or save as
  Markdown, CSV or JSON, and reopen or re-attach what a prompt carried.
- **Vision for iPhone.** `Vision.ipa` (unsigned — sideload it with AltStore or
  Sideloadly, or build `iOS/` in Xcode): add a Spark Swapper box by connection
  code, chat with what it serves, attach photos and PDFs, switch models.

## What's new in 0.18.0 — worktrees, Agent mode, Guardian's people and local models

- **Chats in their own git worktree.** **New Chat ▾ ▸ New Chat in a Worktree…**
  (⌘⌥N) gives a chat its own branch and folder. When the work is done,
  **Merge & Finish** merges it into the branch it came from, deletes the
  worktree and archives the chat. It refuses rather than guesses, and aborts a
  merge that conflicts.
- **A chat archive.** Chats that leave the sidebar are kept on disk as JSON and
  Markdown. Search, read and restore them from **Chat Archive**.
- **Extra folders per chat.** **+ ▸ Add Folder to This Chat…** lets one chat
  work across another project.
- **A tidier sidebar.** A big green **New Chat** button at the top, search, and
  chats under collapsible projects, or newest first with **Projects | Recent**.
- **A searchable model picker,** with filters by where each model comes from.
- **Agent mode (⌘3).** A long-running conversation that saves what it learns,
  writes its own skills (or drafts them for approval, in Settings) and can put
  work on the calendar. Automations moves to ⌘4, and clicking a calendar day
  shows what ran and what will run.
- **Guardian's people and local models.** Signed in under **Settings ▸
  Guardian**, your people appear in the model picker in Agent mode, each with a
  thread of their own. Local models such as Orbital appear under their host's
  name. One Guardian's proxy can serve runs this app's tools; any other can talk
  but can't edit files.
- **Send to Guardian.** Send a whole chat and files, with a directive, to a
  person, an AI Coders project, a project board column or a Kanban column. The
  text goes through the sensitive-data shield by default.
- **Import a backup** from any DSH or Vision, choosing what to bring over.

## What's new in 0.15.0 — the app is now called Vision

<!-- The one place these notes name the app's old name (users need to recognise it); keep it to this sentence. -->
Vision was previously called DSH: the first launch of Vision brings its chats, settings, keys and vault over, so there is nothing to set up again.

- **Moving over.**
  - Quit the old app before you open Vision the first time. If it is still
    open, Vision offers to quit it for you, and changes nothing until it has.
  - macOS keeps its permissions per app, so it asks again for **Screen
    Recording**, **Accessibility** and **Automation** the first time Vision
    needs each one (System Settings ▸ Privacy & Security). It may also ask once
    to let Vision use each key in your Keychain: choose **Always Allow**.
  - Vision keeps its data in `~/Library/Application Support/Vision`. It copies
    the old app's folder there and checks the copy before using it. The old
    folder stays where it was, with a note inside saying where its data went:
    delete it, and the old app in Applications, once you're happy.
  - Projects keep working: the old project folder for skills, agents and
    plugins, and the old instructions file, are still read. New ones go in
    `.vision/` and `VISION.md`.
  - New Amazon Bedrock sign-ins use the AWS profile `vision-bedrock`; models
    you already set up keep the profile they have.
- **The keyboard tool presses the keys it's asked for.** Several letters were
  mapped to the wrong keys (q to p, g and h, j to l) — ⌘T pressed ⌘⌫. Combos
  accept `cmd+s` as well as `cmd,s`, the punctuation keys and F13–F20 work,
  and a misspelt modifier is an error instead of being dropped. One bad combo
  fails the whole call before any key is pressed.
- **The keyboard guard knows the app itself.** It refuses to type into Vision
  by its process, bundle id and executable, not only by the app's name, and it
  refuses when macOS won't say which app is in front (grant Automation) instead
  of typing blind.
- `process_write` with `ctrl-z` sends ^Z instead of pressing Enter.

## Also new since 0.13.0 — connect a Swapper with one code, subscription plans, private models

- **Connect a Spark Swapper with one code.** Copy the connection code from the
  Swapper's Connect tab (Swapper 2.0, on a DGX Spark or a Strix Halo) and
  choose **My Spark Swapper** in the setup wizard. Vision checks the box's
  certificate against the code, shows what it serves with each model's context
  and speed, can switch models or install one the box hasn't downloaded, and
  saves the route with the certificate pinned and an app token in your
  Keychain — your Swapper password isn't kept. Older Swappers still connect
  with an address and login.
- **Several Swapper boxes.** **Settings ▸ Model Servers** lists every box — what
  it serves, its models installed or not (**Install on <box>**), its
  certificate — and the model menu has a section per box. `/swap` lists every
  box's models and switches the box behind the primary, or the one you name.
  Your existing Spark setup is carried over.
- **Subscription plans: GLM, Kimi, Qwen, OpenAI.** A guide for Z.ai's GLM
  Coding Plan and API, Kimi Code and the Moonshot API, Alibaba Cloud's Qwen
  Coding Plan and Model Studio, and the OpenAI API: where to get the key, a
  check with errors in plain words, the plan's models, done. GLM-5.3's
  always-on thinking is handled, Vision identifies itself honestly to Kimi, and
  the Qwen Coding Plan is marked *interactive use only*, so the queue and
  `/goal` won't run on it.
- **The AI roster.** **Settings ▸ AI Models** has a row per model with
  switches for On, Primary, Subagent, Backup and Private, and the model menu
  groups them the same way. A **backup** takes over a turn when the primary
  doesn't answer, and the chat says so.
- **Private models and the sensitive-data shield.** Models on your own network
  are private; online services aren't. Before anything goes to a model that
  isn't private, Vision swaps keys, passwords, emails, phone numbers, ID and card
  numbers and your own custom terms for placeholders, and puts the real values
  back as the answer arrives — a shield on the reply says what was masked.
  Tasks marked `sensitive` run only on a private subagent server. Choose what
  counts, and try it, in Settings ▸ AI Models ▸ Sensitive data.
- **The plan panel.** ⇧⌘P (or the checklist button) shows the selected chat's
  goal, steps, proposed plan and running subagents beside the chat, in both
  modes. It opens by itself when the agent makes a plan.
- **Chats without a project are just chats.** No more asking for a folder: a
  chat without a project is a regular conversation, with your own instructions
  and skills, and a folder of its own for any files. **New Chat Without a
  Project** (⇧⌘N) starts one even while a project is open.
- Any route can trust a self-signed server by its certificate's fingerprint
  (Settings ▸ AI Models ▸ Edit).

## Earlier

- **0.13.0** — several model servers at once (subagents on a second Spark or
  Bedrock, **Make Main**, **Test All**) and Amazon Bedrock, with a guide for
  people new to AWS.
- **0.12.0** — background subagents and background tasks: `agent` with
  `run_in_background` (up to four per chat, `agent_status` / `agent_stop`, an
  idle chat picks the work back up), a bar above the composer, and
  `queue_task` for unattended follow-up work.
- **0.11.0** — the Credentials Vault: API keys and passwords in the Keychain that
  the agent uses as `{{vault:NAME}}` without ever seeing them.
- **0.10.0** — the queue works unattended: model outages retry until the model
  is back, `/goal` runs with no round cap until the model says it's done, and
  a long list of Task Queue fixes.
- **0.9.0** — the Task Queue: queue up work and let the harness run it
  unattended, one task at a time, with a timestamped log.

- **0.8.1** — SGLang 400 fix: tool parameter schemas are always valid JSON
  objects (five specs shipped corrupted in 0.8.0).
- **0.8.0** — Interact with live processes and the machine: `process_*` tools
  (start/read/write/stop/list with streaming, until-matching, named keys),
  `screenshot` / `list_windows` / `screen_watch` / `ui_tree` /
  `inspect_process` / `mouse` / `keyboard` / `focus_app` / `view_image`, and
  the baked-in godot-debugging skill.
- **0.7.0** — Skills: generate, approve, import, export, per-chat selection.
