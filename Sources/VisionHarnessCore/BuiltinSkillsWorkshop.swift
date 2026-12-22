import Foundation

// MARK: - Builtin skills: Godot gameplay, game feel and the Model Workshop
//
// Generated from the skill folders (SKILL.md plus bundled files). Every GDScript
// file here was run on Godot 4.8 headless: the parse check passes,
// movement_check.gd passes the good scripts and fails the classic mistakes
// (body-relative movement, 2D up as +Y, Godot 3 code), and framerate_check.gd
// passes them at 30/60/144 physics ticks and fails a missing delta or a
// constant lerp weight. Every snippet in godot-habits.md passes the parse check.
// game-feel: every code block in its SKILL.md parses on Godot 4.8 and the
// platformer core passes Periscope's platformer2d task; its reference.md is
// exactly Periscope's game_feel.render_markdown() (edit the catalog in
// periscope/packs/game_feel.py and regenerate it, not here), and Periscope's
// tests parse-check every snippet in it on Godot 4.8.
// Edit the text here directly (game-feel's reference.md excepted).

extension SkillBuiltin {
    // MARK: - godot-4-gameplay

    static let godotGameplay = BuiltinSkill(
        slug: "godot-4-gameplay",
        skillMarkdown: #"""
            ---
            name: godot-4-gameplay
            description: >-
              Use whenever you write or fix Godot 4 GDScript: player movement, jumps and game
              feel, Input Map, cameras (follow, shake, first/third-person), collision layers,
              slopes, signals, save files, a game's look. Godot's axes, Godot 3 to 4 renames,
              frame-rate habits, headless checks that prove it works.
            ---

            # Goal

            Godot code that runs on Godot 4 the first time and moves the way the keys say,
            from the player's point of view. Use the verified files next to this skill as
            the starting point, and prove the result with Godot before you call it done.

            # Directions: the rules models get wrong

            - **3D forward is -Z.** A node looks along its `-basis.z` (`Vector3.FORWARD`).
              Right is `+basis.x`, up is `+Y`. Units are metres.
            - **Imported character models usually face +Z** (`Vector3.MODEL_FRONT`), the
              opposite of a camera. If a character walks backwards, turn the *Model child*
              180° (or use `look_at(target, Vector3.UP, true)`), never the body or the input.
            - **2D +Y is DOWN the screen.** Up is `Vector2(0, -1)`. A jump is a negative
              y velocity, and gravity adds to y. `Input.get_vector(left, right, up, down)`
              already returns up as -Y in 2D, so don't flip it.
            - **`Input.get_vector("move_left", "move_right", "move_forward", "move_back")`
              gives forward as NEGATIVE y.** In 3D that maps straight onto -Z:
              `Vector3(input.x, 0, input.y)`.
            - **Move relative to the camera, not the body**, whenever the camera can turn
              separately from the body (third-person, orbit and isometric cameras). Rotate the
              input by the camera's *yaw only*:
              `Basis(Vector3.UP, pivot.global_rotation.y) * Vector3(input.x, 0, input.y)`.
              Using `transform.basis` (the body's own basis) is the classic bug: W goes
              where the body faces, not where the camera looks.
            - **First-person:** the body turns left/right and the head (camera parent) turns
              up/down only. Then `transform.basis * Vector3(input.x, 0, input.y)` is correct.
            - **Clamp pitch** (`clampf(head.rotation.x, deg_to_rad(-89), deg_to_rad(89))`)
              so the view can't flip over. Mouse look reads `InputEventMouseMotion.relative`
              in `_unhandled_input`, only while `Input.mouse_mode == MOUSE_MODE_CAPTURED`.
            - **Face the movement:** rotate the visual Model child, not the body, with
              `lerp_angle` toward `atan2(-dir.x, -dir.z)` (for a model whose front is -Z).
            - **Gravity** comes from `ProjectSettings.get_setting("physics/3d/default_gravity")`
              (or `physics/2d/...`). Only add it when `not is_on_floor()`.
            - **`move_and_slide()` takes no arguments in Godot 4.** Set the `velocity`
              property first. `up_direction` defaults to `Vector3.UP`.

            # Habits that make Godot code right

            `read_file` the bundled `godot-habits.md` for each one as wrong code, right code
            and why (with measured numbers). In short:
            - **Frame rate.** Rates are per second, times `delta`. `velocity` is units per
              second and `move_and_slide()` applies delta itself: never `velocity * delta`
              before it. Smooth toward a target with `lerp(a, b, 1.0 - exp(-k * delta))`,
              never a constant weight like `0.1` per frame (same for `lerp_angle`). Timers,
              cooldowns and coyote time count seconds (`t -= delta`), not frames. Bodies move
              in `_physics_process`. Mouse motion is already a distance: no delta.
            - **Game feel.** Coyote time ~0.1 s, jump buffer ~0.1 s, variable jump (release
              while rising: `velocity.y *= 0.45`), fall gravity x1.5-2.5, and
              `move_toward(velocity.x, axis * max_speed, accel * delta)` for acceleration
              and friction. A jump sets velocity once: no delta.
            - **Cameras.** Follow with the exp weight; the camera is not a child of the player
              (or set `top_level = true`). `spring_arm.add_excluded_object(get_rid())` (or a
              mask without the player's layer), else the camera snaps into the player.
              Camera2D `limit_*` are pixels (cells x `tile_set.tile_size`). Shake = trauma²,
              trauma decays per second, and the offset returns exactly to rest.
            - **Physics.** Slopes: `floor_max_angle`, `floor_snap_length` (2D px, 3D m; the
              1 px default leaves the ground running downhill), `floor_stop_on_slope`.
              Godot 4 skips snapping during a jump: don't zero it. One-way platforms:
              `one_way_collision` on a CollisionShape2D (2D only), on their own layer; drop
              through with `set_collision_mask_value(layer, false)` for ~0.25 s. Layer N is
              the bit `1 << (N - 1)`: `collision_mask = 3` means layers 1 AND 2, so use
              `set_collision_mask_value(3, true)`.
            - **Architecture.** Call down, signal up (`signal died`, `died.emit()`, the parent
              connects). A `.tres` is shared by every node that loads it: keep per-instance
              state on the node, or `duplicate()` it. Save with `FileAccess.store_var`,
              `var_to_str` or `ConfigFile`: JSON turns ints into floats and Vector2 into a
              string. State machines: `enum` + `match`, two thresholds so they don't
              flicker. Cooldowns: a one-shot `Timer` or seconds.
            - **Typed GDScript.** Type variables, parameters and returns
              (`func hit(amount: int) -> void`), `:=` when the value's type is known, `200.0`
              for floats (`var speed := 200` is an int).

            # Input

            Use named Input Map actions (`move_forward`, `move_back`, `move_left`,
            `move_right`, `jump`), never raw keys in gameplay code. Bind them in Project >
            Project Settings > Input Map, using *physical* keys so WASD stays in the same
            place on AZERTY keyboards. `input_setup.gd` creates them in code for prototypes.

            # Starting points (verified on Godot 4.8 with the movement check)

            `read_file` the one you need from this skill's folder:
            - `third_person.gd`: a camera pivot that orbits, camera-relative WASD, the model
              turns to face the movement, jump, mouse look with clamp.
            - `first_person.gd`: the body yaws, the head pitches with a clamp.
            - `topdown2d.gd`: 8-way 2D movement, with up as -Y.
            - `platformer2d.gd`: side view, gravity, jump, sprite flip.
            - `platformer2d_feel.gd`: coyote time, jump buffer, variable jump, faster fall,
              acceleration and friction (verified: coyote, buffer, tap vs held jump).
            - `follow_camera_3d.gd`: smooth follow, the same at 30/60/144 Hz.
            - `screen_shake_2d.gd`: Camera2D trauma shake that settles exactly.
            - `save_game.gd`: save/load that keeps Vector2 and int (an autoload).
            - `input_setup.gd`: WASD + Space actions created in code.
            Each starts with a comment showing the scene tree it expects. Adapt node names
            to the user's scene rather than renaming their nodes.

            # Godot 3 code is the other big failure

            Never write `onready var`, `export var`, `yield(`, `KinematicBody`,
            `move_and_slide(velocity, ...)`, `connect("sig", self, "m")`, `setget`,
            `instance()`, `deg2rad`, `rand_range`. `read_file` the bundled `godot3-to-4.md`
            for the full rename table when you touch older code or tutorials.

            # Prove it with Godot

            1. Parse check (fast, no window):
               `<godot> --headless --path <project> --check-only --script res://player.gd`
               Clean output means it parses. A `Parse Error` names the line.
            2. Movement check: it presses each key with the camera turned 0°, 90°, 180°
               and -45°, then checks the body moved where the camera says:
               `<godot> --headless --path <project> --script <this skill's folder>/movement_check.gd -- res://player.tscn`
               Add `fps` or `tps` after the scene if it guesses the turning node wrong, and
               four action names (`up,down,left,right`) if the project uses other names.
               It prints PASS/FAIL per key and a final `RESULT {json}`. Exit 0 means every check
               passed. A bare `.gd` also works: it builds the child nodes the script names.
            3. Frame-rate check: holds a key at 30, 60 and 144 physics ticks for the same
               time and compares how far the player got (catches a missing delta, constant
               lerp weights, frame counters):
               `<godot> --headless --path <project> --script <this skill's folder>/framerate_check.gd -- res://player.tscn [action] [seconds]`
               Default action `move_right` (2D) or `move_forward` (3D); an action named
               `jump` compares jump height. PASS within 5% (jumps 10%), `RESULT {json}`, exit 0.
            4. Only claim the controls work after these checks pass. Show the user the
               FAIL lines if they don't, then fix the cause (usually the basis or a
               missing delta).

            Find the Godot binary: `godot`, `godot4`,
            `/Applications/Godot.app/Contents/MacOS/Godot`. For running the game
            interactively, follow the `godot-debugging` skill.

            # Art and style

            `read_file` the bundled `art-and-style.md` before you set up the look of a 2D or 3D
            game: pixel-art settings, stretch modes, WorldEnvironment and lighting,
            materials, toon shading, and why a scene can look fine in the editor but flat
            in the game.
            """#,
        files: [
            "third_person.gd": #"""
            extends CharacterBody3D
            ## Third-person character: WASD moves relative to the CAMERA, the body turns to face where it moves.
            ## Scene: CharacterBody3D (this) > CollisionShape3D, Model (Node3D with the mesh), CameraPivot (Node3D) > SpringArm3D > Camera3D

            const SPEED := 5.0
            const JUMP_VELOCITY := 4.5
            const TURN_SPEED := 10.0
            const MOUSE_SENSITIVITY := 0.003

            @onready var pivot: Node3D = $CameraPivot
            @onready var spring_arm: SpringArm3D = $CameraPivot/SpringArm3D
            @onready var model: Node3D = $Model

            var gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity")

            func _ready() -> void:
            	# Without this the arm hits the player's own capsule and the camera snaps into its head.
            	spring_arm.add_excluded_object(get_rid())
            	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

            func _unhandled_input(event: InputEvent) -> void:
            	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
            		pivot.rotate_y(-event.relative.x * MOUSE_SENSITIVITY)
            		pivot.rotation.x = clampf(pivot.rotation.x - event.relative.y * MOUSE_SENSITIVITY, deg_to_rad(-70.0), deg_to_rad(30.0))
            	if event.is_action_pressed("ui_cancel"):
            		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE

            func _physics_process(delta: float) -> void:
            	if not is_on_floor():
            		velocity.y -= gravity * delta
            	if Input.is_action_just_pressed("jump") and is_on_floor():
            		velocity.y = JUMP_VELOCITY

            	# x = left/right, y = forward/back. get_vector returns forward as NEGATIVE y.
            	var input := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
            	# Camera-relative: use the pivot's yaw only, so looking down doesn't slow you.
            	var direction := (Basis(Vector3.UP, pivot.global_rotation.y) * Vector3(input.x, 0.0, input.y)).normalized()
            	if direction:
            		velocity.x = direction.x * SPEED
            		velocity.z = direction.z * SPEED
            		# Godot's forward is -Z: rotate the model so its -Z points along the movement.
            		var target_yaw := atan2(-direction.x, -direction.z)
            		# 1 - exp(-k * delta): the same turn per second at any frame rate.
            		model.rotation.y = lerp_angle(model.rotation.y, target_yaw, 1.0 - exp(-TURN_SPEED * delta))
            	else:
            		velocity.x = move_toward(velocity.x, 0.0, SPEED)
            		velocity.z = move_toward(velocity.z, 0.0, SPEED)
            	move_and_slide()
            """#,
            "first_person.gd": #"""
            extends CharacterBody3D
            ## First-person: the body yaws (left/right), the head pitches (up/down) with a clamp.
            ## Scene: CharacterBody3D (this) > CollisionShape3D, Head (Node3D) > Camera3D

            const SPEED := 5.0
            const MOUSE_SENSITIVITY := 0.002

            @onready var head: Node3D = $Head

            var gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity")

            func _ready() -> void:
            	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

            func _unhandled_input(event: InputEvent) -> void:
            	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
            		rotate_y(-event.relative.x * MOUSE_SENSITIVITY)
            		head.rotation.x = clampf(head.rotation.x - event.relative.y * MOUSE_SENSITIVITY, deg_to_rad(-89.0), deg_to_rad(89.0))

            func _physics_process(delta: float) -> void:
            	if not is_on_floor():
            		velocity.y -= gravity * delta
            	var input := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
            	# The body itself carries the yaw here, so its basis IS the camera's ground direction.
            	var direction := (transform.basis * Vector3(input.x, 0.0, input.y)).normalized()
            	velocity.x = direction.x * SPEED
            	velocity.z = direction.z * SPEED
            	move_and_slide()
            """#,
            "topdown2d.gd": #"""
            extends CharacterBody2D
            ## Top-down 2D: in 2D, +Y points DOWN the screen, so "up" is negative Y.

            const SPEED := 200.0

            func _physics_process(_delta: float) -> void:
            	# get_vector already gives up = (0, -1), matching 2D screen space. Don't flip it.
            	var input := Input.get_vector("move_left", "move_right", "move_up", "move_down")
            	velocity = input * SPEED
            	move_and_slide()
            	if input != Vector2.ZERO:
            		rotation = input.angle()   # sprite drawn facing +X (right)
            """#,
            "platformer2d.gd": #"""
            extends CharacterBody2D
            ## Side-view platformer: gravity pulls toward +Y (down); a jump is a NEGATIVE y velocity.
            ## Scene: CharacterBody2D (this) > CollisionShape2D, Sprite2D

            const SPEED := 220.0
            const JUMP_VELOCITY := -420.0

            @onready var sprite: Sprite2D = $Sprite2D

            var gravity: float = ProjectSettings.get_setting("physics/2d/default_gravity")

            func _physics_process(delta: float) -> void:
            	if not is_on_floor():
            		velocity.y += gravity * delta
            	if Input.is_action_just_pressed("jump") and is_on_floor():
            		velocity.y = JUMP_VELOCITY
            	var axis := Input.get_axis("move_left", "move_right")
            	if axis:
            		velocity.x = axis * SPEED
            	else:
            		velocity.x = move_toward(velocity.x, 0.0, SPEED)
            	move_and_slide()
            	if axis:
            		sprite.flip_h = axis < 0.0
            """#,
            "input_setup.gd": #"""
            extends Node
            ## Prototype-only: create WASD actions in code when the project has no Input Map yet.
            ## For a real project, add them in Project > Project Settings > Input Map instead.

            func _ready() -> void:
            	_bind("move_forward", KEY_W)
            	_bind("move_back", KEY_S)
            	_bind("move_left", KEY_A)
            	_bind("move_right", KEY_D)
            	_bind("jump", KEY_SPACE)

            func _bind(action: StringName, key: Key) -> void:
            	if not InputMap.has_action(action):
            		InputMap.add_action(action)
            	var ev := InputEventKey.new()
            	ev.physical_keycode = key   # physical = same place on AZERTY/QWERTZ keyboards
            	InputMap.action_add_event(action, ev)
            """#,
            "platformer2d_feel.gd": #"""
            extends CharacterBody2D
            ## Side-view platformer with game feel: coyote time, jump buffer, variable jump height,
            ## faster fall, acceleration and friction. Every rate is per SECOND and every timer counts
            ## seconds, so it plays the same at 30, 60 or 144 physics ticks.
            ## Scene: CharacterBody2D (this) > CollisionShape2D, Sprite2D
            ## Input Map: move_left, move_right, jump. 2D +Y is DOWN: a jump is a NEGATIVE y velocity.

            @export var max_speed: float = 220.0        # px/s
            @export var acceleration: float = 1800.0    # px/s² while a key is held (on the floor)
            @export var friction: float = 2400.0        # px/s² when no key is held (on the floor)
            @export var air_control: float = 0.6        # fraction of acceleration/friction in the air
            @export var jump_velocity: float = -420.0   # px/s; negative = up
            @export var coyote_time: float = 0.1        # s after running off a ledge when jump still works
            @export var jump_buffer_time: float = 0.1   # s a jump pressed just before landing is remembered
            @export var jump_cut: float = 0.45          # letting go of jump while rising keeps this much of the speed
            @export var fall_gravity_scale: float = 1.7 # falling pulls harder than rising: a snappier arc
            @export var max_fall_speed: float = 900.0   # px/s

            @onready var sprite: Sprite2D = $Sprite2D

            var gravity: float = ProjectSettings.get_setting("physics/2d/default_gravity")
            var coyote_left: float = 0.0   # seconds, never frames
            var buffer_left: float = 0.0

            func _physics_process(delta: float) -> void:
            	_update_timers(delta)
            	_apply_gravity(delta)
            	_try_jump()
            	_move_horizontally(delta)
            	move_and_slide()

            func _update_timers(delta: float) -> void:
            	if is_on_floor():
            		coyote_left = coyote_time
            	else:
            		coyote_left = maxf(coyote_left - delta, 0.0)
            	if Input.is_action_just_pressed("jump"):
            		buffer_left = jump_buffer_time
            	else:
            		buffer_left = maxf(buffer_left - delta, 0.0)

            func _apply_gravity(delta: float) -> void:
            	if is_on_floor():
            		return
            	var g := gravity
            	if velocity.y > 0.0:   # +Y is down: falling
            		g *= fall_gravity_scale
            	velocity.y = minf(velocity.y + g * delta, max_fall_speed)

            func _try_jump() -> void:
            	# A buffered press fires as soon as the body is on the floor or still inside coyote time.
            	if buffer_left > 0.0 and coyote_left > 0.0:
            		velocity.y = jump_velocity   # an instant change: no delta here
            		buffer_left = 0.0
            		coyote_left = 0.0
            		if not Input.is_action_pressed("jump"):
            			velocity.y *= jump_cut   # a buffered tap that was already let go: a short hop
            	# Variable height: releasing jump early cuts the rise short.
            	if Input.is_action_just_released("jump") and velocity.y < 0.0:
            		velocity.y *= jump_cut

            func _move_horizontally(delta: float) -> void:
            	var axis := Input.get_axis("move_left", "move_right")
            	var rate := acceleration if axis != 0.0 else friction
            	if not is_on_floor():
            		rate *= air_control
            	# move_toward with rate * delta: the same speed-up in one second at any frame rate.
            	velocity.x = move_toward(velocity.x, axis * max_speed, rate * delta)
            	if axis != 0.0:
            		sprite.flip_h = axis < 0.0
            """#,
            "follow_camera_3d.gd": #"""
            extends Camera3D
            ## Smooth follow camera: eases toward the target with an exponential weight, so it closes the
            ## same share of the gap per SECOND at 30, 60 or 144 Hz. (A constant weight such as
            ## lerp(a, b, 0.1) every frame moves faster at higher frame rates.)
            ## Scene: Level (Node3D) > Player (CharacterBody3D), FollowCamera (Camera3D, this)
            ##   The camera is NOT a child of the player (a child follows rigidly, with no smoothing).
            ##   To keep it inside the player scene instead, set top_level = true on it.
            ##   Assign `target` in the Inspector (the player, or a Marker3D on it).

            @export var target: Node3D
            @export var offset: Vector3 = Vector3(0.0, 4.0, 7.0)   # world space: above and behind (+Z)
            @export var smoothing: float = 5.0   # 1/s; higher is snappier (63% of the gap closes in 1/smoothing s)
            @export var look_smoothing: float = 10.0
            @export var look_at_target: bool = true

            var _look_point: Vector3

            func _ready() -> void:
            	if target != null:
            		global_position = target.global_position + offset
            		_look_point = target.global_position

            # The target moves in _physics_process, so follow it there too (no jitter).
            # With physics interpolation on (Project Settings > Physics > Common), use _process instead.
            func _physics_process(delta: float) -> void:
            	if target == null:
            		return
            	var goal := target.global_position + offset
            	global_position = global_position.lerp(goal, 1.0 - exp(-smoothing * delta))
            	if look_at_target:
            		_look_point = _look_point.lerp(target.global_position, 1.0 - exp(-look_smoothing * delta))
            		var to_target := _look_point - global_position
            		# look_at fails when the direction is zero or parallel to UP.
            		if to_target.length_squared() > 0.0001 and absf(to_target.normalized().dot(Vector3.UP)) < 0.999:
            			look_at(_look_point, Vector3.UP)
            """#,
            "screen_shake_2d.gd": #"""
            extends Camera2D
            ## Screen shake with "trauma": each hit adds trauma (0..1), the shake is trauma² (small hits
            ## barely shake, big ones really do), and trauma decays per SECOND, so the camera always comes
            ## back to exactly where it rests.
            ## Scene: Player (CharacterBody2D) > Camera2D (this). Call add_trauma(0.4) on a hit, 0.8 on an explosion.
            ## Rotation shake needs ignore_rotation = false on this camera; leave max_roll at 0 otherwise.

            @export var decay: float = 1.6                       # trauma lost per second: a full shake lasts ~0.6 s
            @export var max_offset: Vector2 = Vector2(18.0, 14.0)   # px at trauma 1
            @export var max_roll: float = 0.0                    # radians at trauma 1 (try 0.05)
            @export var frequency: float = 18.0                  # how fast the shake wobbles

            var trauma: float = 0.0
            var _rest_offset: Vector2
            var _rest_rotation: float
            var _time: float = 0.0
            var _noise := FastNoiseLite.new()

            func _ready() -> void:
            	_rest_offset = offset
            	_rest_rotation = rotation
            	_noise.seed = randi()
            	_noise.frequency = 1.0

            func add_trauma(amount: float) -> void:
            	trauma = clampf(trauma + amount, 0.0, 1.0)

            func _process(delta: float) -> void:
            	if trauma <= 0.0:
            		return
            	trauma = maxf(trauma - decay * delta, 0.0)
            	if trauma == 0.0:
            		# Back to the exact rest pose: no drift left behind.
            		offset = _rest_offset
            		rotation = _rest_rotation
            		return
            	_time += delta
            	var shake := trauma * trauma
            	var t := _time * frequency
            	var wobble := Vector2(_noise.get_noise_2d(t, 0.0), _noise.get_noise_2d(0.0, t))
            	offset = _rest_offset + max_offset * shake * wobble
            	rotation = _rest_rotation + max_roll * shake * _noise.get_noise_2d(t, t)
            """#,
            "save_game.gd": #"""
            extends Node
            ## Save and load game state without losing types: Vector2 stays Vector2, int stays int.
            ## Scene: none. Add this script as an autoload named SaveGame (Project Settings > Globals > Autoload),
            ##   then call SaveGame.save_game({...}) and SaveGame.load_game() from anywhere.
            ## FileAccess.store_var/get_var keep every built-in type (Vector2/3, Color, int vs float, nested
            ## Arrays and Dictionaries). JSON does not: it turns ints into floats and Vector2(3, 4) into the
            ## string "(3, 4)". Use ConfigFile for settings, var_to_str/str_to_var for a readable text save.

            const SAVE_PATH := "user://savegame.dat"
            const SETTINGS_PATH := "user://settings.cfg"
            const SAVE_VERSION := 1

            func save_game(data: Dictionary) -> Error:
            	var file := FileAccess.open(SAVE_PATH, FileAccess.WRITE)
            	if file == null:
            		return FileAccess.get_open_error()
            	file.store_var({"version": SAVE_VERSION, "data": data})
            	return OK

            ## Returns {} when there's no save or it's from another version. Read values with a typed default:
            ##   var pos: Vector2 = data.get("position", Vector2.ZERO)
            func load_game() -> Dictionary:
            	if not FileAccess.file_exists(SAVE_PATH):
            		return {}
            	var file := FileAccess.open(SAVE_PATH, FileAccess.READ)
            	if file == null:
            		return {}
            	var stored: Variant = file.get_var()   # never get_var(true): that would decode objects (code)
            	if not (stored is Dictionary):
            		return {}
            	var save: Dictionary = stored
            	if save.get("version", 0) != SAVE_VERSION:
            		return {}
            	return save.get("data", {})

            func save_settings(volume_db: float, fullscreen: bool) -> Error:
            	var config := ConfigFile.new()
            	config.set_value("audio", "volume_db", volume_db)
            	config.set_value("video", "fullscreen", fullscreen)
            	return config.save(SETTINGS_PATH)

            func load_settings() -> ConfigFile:
            	var config := ConfigFile.new()
            	config.load(SETTINGS_PATH)   # a missing file leaves it empty; get_value then returns the default
            	return config

            ## Example: what a player save holds, and reading it back with types.
            func save_player(player: Node2D, coins: int, inventory: Array[String]) -> Error:
            	return save_game({
            		"position": player.global_position,
            		"coins": coins,
            		"inventory": inventory,
            		"level": get_tree().current_scene.scene_file_path if get_tree().current_scene else "",
            	})

            func restore_player(player: Node2D) -> int:
            	var data := load_game()
            	player.global_position = data.get("position", player.global_position)
            	var coins: int = data.get("coins", 0)
            	return coins
            """#,
            "movement_check.gd": #"""
            extends SceneTree
            ## Checks that a player moves the way the keys say, from the CAMERA's point of view.
            ## Run it with Godot itself (headless, no window):
            ##   godot --headless --path <project> --script <this file> -- res://player.tscn [mode] [actions]
            ## mode: auto (default) | 3d | fps (the body turns) | tps (a camera pivot turns) | topdown2d | platformer2d
            ## actions: four Input Map names, forward,back,left,right (3D) or up,down,left,right (2D).
            ##   Defaults: move_forward,move_back,move_left,move_right / move_up,move_down,move_left,move_right
            ## A .gd file works too: it is attached to a default body (3D: CameraPivot > SpringArm3D > Camera3D, Model; 2D: Sprite2D).
            ## Prints one line per check, then "RESULT {json}". Exit code 0 = every check passed.

            const PRESS_FRAMES := 30
            const SETTLE_FRAMES := 8
            const YAWS := [0.0, 90.0, 180.0, -45.0]

            var target := ""
            var mode := "auto"
            var actions: Array = []
            var body: Node = null
            var camera: Camera3D = null
            var yaw_node: Node3D = null
            var checks: Array = []
            var queue: Array = []
            var cur: Dictionary = {}
            var frame := 0
            var start_pos = null
            var expect = null
            var min_y := 0.0
            var spawn = null
            var failed_setup := ""

            func _initialize() -> void:
            	var args := OS.get_cmdline_user_args()
            	if args.is_empty():
            		_abort("usage: --script movement_check.gd -- res://player.tscn [auto|3d|fps|tps|topdown2d|platformer2d] [a,b,c,d]")
            		return
            	target = args[0]
            	if args.size() > 1: mode = args[1]
            	if args.size() > 2: actions = Array(args[2].split(","))
            	if not ResourceLoader.exists(target):
            		_abort("can't find %s in this project (use a res:// path)" % target)
            		return
            	body = _instance(target)
            	if body == null:
            		return
            	var is3d := body is CharacterBody3D or body is RigidBody3D or body is Node3D
            	if mode == "auto":
            		mode = "3d" if is3d else "2d?"
            	var three := mode in ["3d", "fps", "tps"]
            	if actions.is_empty():
            		actions = ["move_forward", "move_back", "move_left", "move_right"] if three else ["move_up", "move_down", "move_left", "move_right"]
            	if actions.size() != 4:
            		_abort("actions must be four names: forward/up, back/down, left, right")
            		return
            	var keys := [KEY_W, KEY_S, KEY_A, KEY_D]
            	for i in 4:
            		_ensure_action(actions[i], keys[i])
            	_ensure_action("jump", KEY_SPACE)
            	if three:
            		_setup_3d()
            	else:
            		_setup_2d()

            func _instance(path: String) -> Node:
            	var res = load(path)
            	if res == null:
            		_abort("couldn't load %s (parse error? run with --check-only first)" % path)
            		return null
            	if res is PackedScene:
            		var n: Node = res.instantiate()
            		if n == null:
            			_abort("couldn't instantiate %s" % path)
            		return n
            	if res is GDScript:
            		if not res.can_instantiate():
            			_abort("%s doesn't compile (parse error). Check it with: godot --headless --path <project> --check-only --script %s" % [path, path])
            			return null
            		var base: String = res.get_instance_base_type()
            		var n: Node
            		var is3d := base in ["CharacterBody3D", "Node3D", "RigidBody3D"]
            		if is3d:
            			n = CharacterBody3D.new() if base == "CharacterBody3D" else Node3D.new()
            			var cs := CollisionShape3D.new(); cs.shape = CapsuleShape3D.new(); cs.name = "CollisionShape3D"; n.add_child(cs)
            		elif base in ["CharacterBody2D", "Node2D", "RigidBody2D"]:
            			n = CharacterBody2D.new() if base == "CharacterBody2D" else Node2D.new()
            			var cs2 := CollisionShape2D.new(); var r := RectangleShape2D.new(); r.size = Vector2(16, 16); cs2.shape = r; cs2.name = "CollisionShape2D"; n.add_child(cs2)
            		else:
            			_abort("%s extends %s; expected CharacterBody3D or CharacterBody2D" % [path, base])
            			return null
            		_build_rig(n, res.source_code, is3d)
            		n.set_script(res)
            		return n
            	_abort("%s is neither a scene nor a script" % path)
            	return null

            ## For a bare .gd: build the child nodes the script refers to ($Head/Camera3D, get_node("Pivot")),
            ## with a guessed type per name, and make sure there is a camera to be relative to.
            func _build_rig(n: Node, src: String, is3d: bool) -> void:
            	var paths: Array = []
            	var re := RegEx.new()
            	re.compile("\\$\"?([A-Za-z0-9_/]+)\"?|get_node(?:_or_null)?\\(\"([A-Za-z0-9_/]+)\"\\)")
            	for m in re.search_all(src):
            		var p: String = m.get_string(1) if m.get_string(1) != "" else m.get_string(2)
            		if p != "" and not p.begins_with("/") and not paths.has(p):
            			paths.append(p)
            	var has_camera := false
            	for p in paths:
            		var parent: Node = n
            		var parts: PackedStringArray = p.split("/")
            		for j in parts.size():
            			var part: String = parts[j]
            			var existing := parent.get_node_or_null(part)
            			if existing == null:
            				existing = _guess_node(part, is3d)
            				existing.name = part
            				parent.add_child(existing)
            			if existing is Camera3D or existing is Camera2D: has_camera = true
            			parent = existing
            	if is3d and not has_camera:
            		# Put the camera under a head/pivot the script mentions, else on a default third-person pivot.
            		var holder: Node = null
            		for name in ["Head", "Neck", "CameraPivot", "Pivot", "CameraRig", "Gimbal", "SpringArm3D", "Twist", "Pitch"]:
            			var found := n.find_child(name, true, false)
            			if found is Node3D: holder = found; break
            		if holder == null:
            			holder = Node3D.new(); holder.name = "CameraPivot"; n.add_child(holder)
            		var cam := Camera3D.new(); cam.name = "Camera3D"; holder.add_child(cam)
            		print("NOTE built a default rig for the bare script: camera under '%s' (pass a .tscn to test your real scene)" % holder.name)
            	if is3d and n.find_child("Model", true, false) == null and n.find_child("Mesh", true, false) == null:
            		var model := Node3D.new(); model.name = "Model"; n.add_child(model)
            	if not is3d and n.find_child("Sprite2D", true, false) == null:
            		var spr := Sprite2D.new(); spr.name = "Sprite2D"; n.add_child(spr)

            func _guess_node(name: String, is3d: bool) -> Node:
            	var l := name.to_lower()
            	if "springarm" in l: return SpringArm3D.new()
            	if l.ends_with("camera") or l.ends_with("camera3d") or l.ends_with("camera2d") or l.ends_with("cam"):
            		return Camera3D.new() if is3d else Camera2D.new()
            	if "animationtree" in l: return AnimationTree.new()
            	if "anim" in l and "sprite" in l: return AnimatedSprite2D.new() if not is3d else AnimatedSprite3D.new()
            	if "animation" in l or l == "anim": return AnimationPlayer.new()
            	if "sprite" in l: return Sprite2D.new() if not is3d else Sprite3D.new()
            	if "ray" in l: return RayCast3D.new() if is3d else RayCast2D.new()
            	if "timer" in l: return Timer.new()
            	if "audio" in l or "sound" in l or "sfx" in l: return AudioStreamPlayer3D.new() if is3d else AudioStreamPlayer2D.new()
            	if "collision" in l: return CollisionShape3D.new() if is3d else CollisionShape2D.new()
            	if "mesh" in l: return MeshInstance3D.new()
            	if "label" in l: return Label.new()
            	return Node3D.new() if is3d else Node2D.new()

            func _ensure_action(action: String, key: Key) -> void:
            	if InputMap.has_action(action):
            		return
            	InputMap.add_action(action)
            	var ev := InputEventKey.new()
            	ev.physical_keycode = key
            	InputMap.action_add_event(action, ev)
            	print("NOTE action '%s' wasn't in the Input Map; added it for this check (bind it in Project Settings > Input Map)" % action)

            func _setup_3d() -> void:
            	var floor := StaticBody3D.new()
            	var cs := CollisionShape3D.new(); var box := BoxShape3D.new(); box.size = Vector3(400, 1, 400); cs.shape = box
            	floor.add_child(cs); floor.position = Vector3(0, -0.5, 0)
            	root.add_child(floor)
            	root.add_child(body)
            	body.position = Vector3(0, 1, 0)   # a direct child of root: the same as global, and safe before the tree runs
            	var cams := body.find_children("*", "Camera3D", true, false)
            	if cams.is_empty():
            		print("NOTE no Camera3D inside the player scene: checking against world axes (Godot forward is -Z)")
            	else:
            		camera = cams[0]
            		# The node that turns the view left/right: the camera's top ancestor below the body, or the body itself.
            		var n: Node = camera
            		while n.get_parent() != body and n.get_parent() != null:
            			n = n.get_parent()
            		yaw_node = n if n != camera and n is Node3D else body
            		if mode == "fps" or (mode != "tps" and String(yaw_node.name).to_lower() in ["head", "neck", "pitch", "eyes"]):
            			yaw_node = body   # first person: the body turns left/right, the head only looks up/down
            		print("NOTE turning the view with %s (mode fps = the body turns, tps = the camera pivot turns)" % ("the body itself" if yaw_node == body else "'%s'" % yaw_node.name))
            	if mode in ["fps", "tps"]:
            		mode = "3d"
            	for yaw in YAWS:
            		for i in 4:
            			queue.append({"yaw": yaw, "i": i})

            func _setup_2d() -> void:
            	var floor := StaticBody2D.new()
            	var cs := CollisionShape2D.new(); var r := RectangleShape2D.new(); r.size = Vector2(8000, 20); cs.shape = r
            	floor.add_child(cs); floor.position = Vector2(0, 120)
            	if mode == "platformer2d" or mode == "2d?":
            		root.add_child(floor)
            	else:
            		floor.free()
            	root.add_child(body)
            	body.position = Vector2(0, 0)
            	if mode == "2d?":
            		queue.append({"detect": true})
            	else:
            		_queue_2d()

            func _queue_2d() -> void:
            	if mode == "topdown2d":
            		for i in 4:
            			queue.append({"i": i})
            	else:
            		queue.append({"i": 2}); queue.append({"i": 3}); queue.append({"jump": true})

            func _physics_process(_delta: float) -> bool:
            	if failed_setup != "":
            		return true
            	if cur.is_empty():
            		if queue.is_empty():
            			_finish()
            			return true
            		cur = queue.pop_front()
            		frame = 0
            		_begin()
            	frame += 1
            	_step()
            	return false

            func _begin() -> void:
            	for a in actions + ["jump"]:
            		Input.action_release(a)
            	if mode == "3d":
            		if cur.has("yaw"):
            			body.global_position = Vector3(0, 1, 0)
            			if "velocity" in body: body.velocity = Vector3.ZERO
            			if yaw_node == body:
            				body.rotation.y = deg_to_rad(cur.yaw)
            			elif yaw_node != null:
            				yaw_node.rotation.y = deg_to_rad(cur.yaw)
            	else:
            		if spawn == null: spawn = body.global_position
            		body.global_position = spawn
            		if "velocity" in body: body.velocity = Vector2.ZERO

            func _step() -> void:
            	if cur.has("detect"):
            		if frame == 1: start_pos = body.global_position
            		if frame == 40:
            			var drop: float = body.global_position.y - start_pos.y
            			mode = "platformer2d" if drop > 2.0 else "topdown2d"
            			print("NOTE no keys pressed: the body %s, so this is a %s game" % ["fell" if drop > 2.0 else "stayed put", "platformer" if mode == "platformer2d" else "top-down"])
            			spawn = body.global_position
            			_queue_2d()
            			cur = {}
            		return
            	if cur.has("jump"):
            		if frame == SETTLE_FRAMES:
            			start_pos = body.global_position; min_y = start_pos.y
            			Input.action_press("jump")
            		elif frame == SETTLE_FRAMES + 3:
            			Input.action_release("jump")
            		elif frame > SETTLE_FRAMES:
            			min_y = min(min_y, body.global_position.y)
            		if frame == SETTLE_FRAMES + 120:
            			var height: float = start_pos.y - min_y
            			var landed: bool = body.is_on_floor() if body.has_method("is_on_floor") else true
            			_add("jump", height > 4.0 and landed, "rose %.1f px (up is -Y in 2D), back on the floor: %s" % [height, landed])
            			cur = {}
            		return
            	if frame == SETTLE_FRAMES:
            		start_pos = body.global_position
            		expect = _expected(cur.i)
            		Input.action_press(actions[cur.i])
            	elif frame == SETTLE_FRAMES + PRESS_FRAMES:
            		Input.action_release(actions[cur.i])
            		var moved = body.global_position - start_pos
            		var label: String = actions[cur.i]
            		if mode == "3d":
            			label = "%s @ camera yaw %d°" % [label, int(cur.yaw)]
            			var flat := Vector3(moved.x, 0, moved.z)
            			if flat.length() < 0.05:
            				_add(label, false, "didn't move")
            			else:
            				var d: float = flat.normalized().dot(expect)
            				var ok: bool = d >= 0.95 and absf(moved.y) < 0.1
            				_add(label, ok, "went %s, wanted %s (match %.2f%s)%s" % [_v3(flat.normalized()), _v3(expect), d, "" if absf(moved.y) < 0.1 else ", drifted %.2f in Y" % moved.y, _facing(flat)])
            		else:
            			var m2: Vector2 = moved
            			if mode == "platformer2d": m2.y = 0.0
            			if m2.length() < 0.5:
            				_add(label, false, "didn't move")
            			else:
            				var d2: float = m2.normalized().dot(expect)
            				_add(label, d2 >= 0.95, "went %s, wanted %s (2D: +Y is DOWN) (match %.2f)" % [_v2(m2.normalized()), _v2(expect), d2])
            		cur = {}

            func _expected(i: int):
            	if mode == "3d":
            		var f := Vector3(0, 0, -1)
            		var r := Vector3(1, 0, 0)
            		if camera != null:
            			var b := camera.global_transform.basis
            			f = Vector3(-b.z.x, 0, -b.z.z).normalized()
            			r = Vector3(b.x.x, 0, b.x.z).normalized()
            		return [f, -f, -r, r][i]
            	return [Vector2(0, -1), Vector2(0, 1), Vector2(-1, 0), Vector2(1, 0)][i]

            func _visual() -> Node3D:
            	for name in ["Model", "Mesh", "Skin", "Visual", "Visuals", "Armature", "Character"]:
            		var n := body.find_child(name, true, false)
            		if n is Node3D: return n
            	return null

            ## Info only (not a pass/fail): does the visual child face the way it moved, with its -Z?
            func _facing(flat: Vector3) -> String:
            	if yaw_node == body:
            		return ""
            	var vis := _visual()
            	if vis == null:
            		return ""
            	var face := -vis.global_transform.basis.z
            	face.y = 0
            	var d := face.normalized().dot(flat.normalized())
            	return "; '%s' faces the movement: %s (%.2f)" % [vis.name, "yes" if d > 0.9 else "no — rotate it so its -Z points along the velocity", d]

            func _add(name: String, ok: bool, detail: String) -> void:
            	checks.append({"name": name, "ok": ok, "detail": detail})
            	print("%s %s: %s" % ["PASS" if ok else "FAIL", name, detail])

            func _v3(v: Vector3) -> String:
            	return "(%.2f, %.2f, %.2f)" % [v.x, v.y, v.z]

            func _v2(v: Vector2) -> String:
            	return "(%.2f, %.2f)" % [v.x, v.y]

            func _abort(msg: String) -> void:
            	failed_setup = msg
            	print("RESULT " + JSON.stringify({"ok": false, "error": msg, "checks": []}))
            	quit(2)

            func _finish() -> void:
            	var ok := not checks.is_empty()
            	for c in checks:
            		ok = ok and c.ok
            	print("RESULT " + JSON.stringify({"ok": ok, "mode": mode, "target": target, "checks": checks}))
            	quit(0 if ok else 1)
            """#,
            "framerate_check.gd": #"""
            extends SceneTree
            ## Checks that a player moves the same at 30, 60 and 144 physics ticks per second.
            ## Code that forgets delta (velocity.x += 20), smooths with a constant lerp weight
            ## (lerp(v, target, 0.1)) or counts frames instead of seconds moves a different distance
            ## at each rate, so the game plays differently on a faster or slower machine.
            ## Run it with Godot itself (headless, no window):
            ##   godot --headless --path <project> --script <this file> -- res://player.tscn [action] [seconds]
            ## action: the Input Map action held down. Default move_right (2D) or move_forward (3D).
            ##   An action with "jump" in its name measures the jump height instead of the distance.
            ## seconds: how long it's held (default 1.0), the same simulated time at every rate.
            ## A .gd file works too: it is attached to a default body with the child nodes it names.
            ## Prints one line per rate, PASS/FAIL, then "RESULT {json}". Exit 0 = within 5% at every rate
            ## (10% for a jump's height).

            const RATES := [30, 60, 144]
            const SETTLE_SECONDS := 1.0
            const TOLERANCE := 0.05
            const JUMP_TOLERANCE := 0.1   # a jump's peak is a few % higher at 30 Hz even in correct code (Euler steps)

            var target := ""
            var action := ""
            var seconds := 1.0
            var is3d := false
            var runs: Array = []

            func _initialize() -> void:
            	var args := OS.get_cmdline_user_args()
            	if args.is_empty():
            		_finish_error("usage: --script framerate_check.gd -- res://player.tscn [action] [seconds]")
            		return
            	target = args[0]
            	if args.size() > 1: action = args[1]
            	if args.size() > 2: seconds = maxf(args[2].to_float(), 0.1)
            	if not ResourceLoader.exists(target):
            		_finish_error("can't find %s in this project (use a res:// path)" % target)
            		return
            	_run()

            func _run() -> void:
            	await physics_frame
            	var probe := _instance()
            	if probe == null:
            		return
            	is3d = probe is Node3D
            	probe.free()
            	if action == "":
            		action = "move_forward" if is3d else "move_right"
            	for a: String in ["move_forward", "move_back", "move_left", "move_right", "move_up", "move_down", "jump", action]:
            		_ensure_action(a)
            	var original: int = Engine.physics_ticks_per_second
            	for rate: int in RATES:
            		var run: Dictionary = await _measure(rate)
            		if run.is_empty():
            			return
            		runs.append(run)
            	Engine.physics_ticks_per_second = original
            	_finish()

            ## One run: a fresh player on a floor, settled for SETTLE_SECONDS, then the action held for `seconds`.
            func _measure(rate: int) -> Dictionary:
            	Engine.physics_ticks_per_second = rate
            	# Steps already queued in this frame keep the old delta: wait until the new one is in use.
            	await process_frame
            	var delta := 0.0
            	for i in 30:
            		await physics_frame
            		delta = root.get_physics_process_delta_time()
            		if absf(delta - 1.0 / rate) < 0.0001:
            			break
            	var world: Node = Node3D.new() if is3d else Node2D.new()
            	root.add_child(world)
            	_add_floor(world)
            	var body := _instance()
            	if body == null:
            		return {}
            	world.add_child(body)
            	if is3d:
            		body.global_position = Vector3(0, 1, 0)
            	else:
            		body.global_position = Vector2(0, 0)
            	for a: StringName in InputMap.get_actions():
            		Input.action_release(a)
            	for i: int in int(round(SETTLE_SECONDS * rate)):
            		await physics_frame
            	var start: Variant = body.global_position
            	var peak := 0.0
            	var steps := int(round(seconds * rate))
            	Input.action_press(action)
            	for i in steps:
            		await physics_frame
            		peak = maxf(peak, _rise(start, body.global_position))
            	Input.action_release(action)
            	var moved: Variant = body.global_position - start
            	var amount := peak if "jump" in action else _distance(moved)
            	var unit := "m" if is3d else "px"
            	print("%d Hz (physics delta %.5f s): %s %.3f %s in %d steps = %.2f s" % [rate, delta, "rose" if "jump" in action else "moved", amount, unit, steps, steps * delta])
            	root.remove_child(world)
            	world.free()
            	return {"rate": rate, "delta": delta, "steps": steps, "amount": amount}

            func _distance(moved: Variant) -> float:
            	if moved is Vector3:
            		var m3: Vector3 = moved
            		return Vector2(m3.x, m3.z).length()   # along the ground
            	var m2: Vector2 = moved
            	return m2.length()

            func _rise(start: Variant, now: Variant) -> float:
            	if now is Vector3:
            		return (now as Vector3).y - (start as Vector3).y
            	return (start as Vector2).y - (now as Vector2).y   # 2D: up is -Y

            func _add_floor(world: Node) -> void:
            	if is3d:
            		var floor3 := StaticBody3D.new()
            		var cs3 := CollisionShape3D.new(); var box := BoxShape3D.new(); box.size = Vector3(4000, 1, 4000); cs3.shape = box
            		floor3.add_child(cs3); floor3.position = Vector3(0, -0.5, 0)
            		world.add_child(floor3)
            	else:
            		var floor2 := StaticBody2D.new()
            		var cs2 := CollisionShape2D.new(); var rect := RectangleShape2D.new(); rect.size = Vector2(100000, 20); cs2.shape = rect
            		floor2.add_child(cs2); floor2.position = Vector2(0, 120)
            		world.add_child(floor2)

            func _instance() -> Node:
            	var res: Resource = load(target)
            	if res == null:
            		_finish_error("couldn't load %s (parse error? run it with --check-only first)" % target)
            		return null
            	if res is PackedScene:
            		return (res as PackedScene).instantiate()
            	if not (res is GDScript):
            		_finish_error("%s is neither a scene nor a script" % target)
            		return null
            	if not (res as GDScript).can_instantiate():
            		_finish_error("%s doesn't compile (parse error). Check it with: godot --headless --path <project> --check-only --script %s" % [target, target])
            		return null
            	var script := res as GDScript
            	var base: String = script.get_instance_base_type()
            	var n: Node
            	if base in ["CharacterBody3D", "RigidBody3D", "Node3D"]:
            		n = CharacterBody3D.new() if base == "CharacterBody3D" else Node3D.new()
            		var cs3 := CollisionShape3D.new(); cs3.shape = CapsuleShape3D.new(); cs3.name = "CollisionShape3D"; n.add_child(cs3)
            	elif base in ["CharacterBody2D", "RigidBody2D", "Node2D"]:
            		n = CharacterBody2D.new() if base == "CharacterBody2D" else Node2D.new()
            		var cs2 := CollisionShape2D.new(); var rect := RectangleShape2D.new(); rect.size = Vector2(16, 16)
            		cs2.shape = rect; cs2.name = "CollisionShape2D"; n.add_child(cs2)
            	else:
            		_finish_error("%s extends %s; expected CharacterBody3D or CharacterBody2D" % [target, base])
            		return null
            	_build_children(n, script.source_code, n is Node3D)
            	n.set_script(script)
            	return n

            ## For a bare .gd: create the child nodes it refers to ($Head/Camera3D, get_node("Pivot")).
            func _build_children(n: Node, src: String, three: bool) -> void:
            	var re := RegEx.new()
            	re.compile("\\$\"?([A-Za-z0-9_/]+)\"?|get_node(?:_or_null)?\\(\"([A-Za-z0-9_/]+)\"\\)")
            	for m: RegExMatch in re.search_all(src):
            		var p: String = m.get_string(1) if m.get_string(1) != "" else m.get_string(2)
            		if p == "" or p.begins_with("/"):
            			continue
            		var parent: Node = n
            		for part: String in p.split("/"):
            			var existing := parent.get_node_or_null(NodePath(part))
            			if existing == null:
            				existing = _guess_node(part, three)
            				existing.name = part
            				parent.add_child(existing)
            			parent = existing

            func _guess_node(name: String, three: bool) -> Node:
            	var l := name.to_lower()
            	if "springarm" in l: return SpringArm3D.new()
            	if l.ends_with("camera") or l.ends_with("camera3d") or l.ends_with("camera2d") or l.ends_with("cam"):
            		return Camera3D.new() if three else Camera2D.new()
            	if "anim" in l and "sprite" in l: return AnimatedSprite3D.new() if three else AnimatedSprite2D.new()
            	if "animation" in l or l == "anim": return AnimationPlayer.new()
            	if "sprite" in l: return Sprite3D.new() if three else Sprite2D.new()
            	if "ray" in l: return RayCast3D.new() if three else RayCast2D.new()
            	if "timer" in l: return Timer.new()
            	if "label" in l: return Label.new()
            	return Node3D.new() if three else Node2D.new()

            func _ensure_action(a: String) -> void:
            	if InputMap.has_action(a):
            		return
            	InputMap.add_action(a)
            	if a == action:
            		print("NOTE action '%s' wasn't in the Input Map; added it for this check" % a)

            func _finish() -> void:
            	var lo := INF
            	var hi := 0.0
            	var rates_ok := true
            	for r: Dictionary in runs:
            		lo = minf(lo, r["amount"])
            		hi = maxf(hi, r["amount"])
            		rates_ok = rates_ok and absf(float(r["delta"]) - 1.0 / float(r["rate"])) < 0.0001
            	var spread := (hi - lo) / hi if hi > 0.0 else 0.0
            	var moved := hi > 0.001
            	var allowed := JUMP_TOLERANCE if "jump" in action else TOLERANCE
            	var ok := moved and rates_ok and spread <= allowed
            	var names := PackedStringArray()
            	for r: int in RATES:
            		names.append(str(r))
            	var detail := "spread %.1f%% across %s Hz (allowed %d%%)" % [spread * 100.0, "/".join(names), int(allowed * 100.0)]
            	if not moved:
            		detail = "the player didn't move while '%s' was held (is that the right action?)" % action
            	elif not rates_ok:
            		detail = "the physics rate didn't change (Engine.physics_ticks_per_second is locked?)"
            	elif not ok:
            		detail += ": something is per frame, not per second. Multiply rates by delta, use lerp weight 1.0 - exp(-k * delta), count seconds not frames"
            	print("%s same %s at every physics rate: %s" % ["PASS" if ok else "FAIL", "jump height" if "jump" in action else "distance", detail])
            	print("RESULT " + JSON.stringify({"ok": ok, "target": target, "action": action, "seconds": seconds, "spread": spread, "runs": runs}))
            	quit(0 if ok else 1)

            func _finish_error(msg: String) -> void:
            	print("RESULT " + JSON.stringify({"ok": false, "error": msg, "runs": []}))
            	quit(2)
            """#,
            "godot3-to-4.md": #"""
            # Godot 3 → Godot 4: what changed

            Every Godot 4 form on the right was checked against Godot 4.8 (`--check-only`).
            For a whole project, Godot's own converter exists (`--convert-3to4`). Its output
            still needs review.

            ## GDScript syntax

            | Godot 3 | Godot 4 |
            |---|---|
            | `onready var x = $X` | `@onready var x: Node = $X` |
            | `export var speed = 5.0` | `@export var speed := 5.0` |
            | `export(int, 0, 10) var n` | `@export_range(0, 10) var n: int` |
            | `tool` (top of file) | `@tool` |
            | `yield(get_tree().create_timer(1), "timeout")` | `await get_tree().create_timer(1.0).timeout` |
            | `yield(obj, "done")` | `await obj.done` |
            | `connect("pressed", self, "_on_pressed")` | `pressed.connect(_on_pressed)` |
            | `emit_signal("hit", 2)` | `hit.emit(2)` |
            | `var hp setget set_hp, get_hp` | `var hp: int:` + indented `set(value):` / `get:` blocks, or `var hp: int: set = set_hp, get = get_hp` |
            | `funcref(obj, "m")` | `obj.m` (a Callable); `Callable(obj, "m")` |
            | `master` / `puppet` / `remote func` | `@rpc("any_peer") func` |
            | `.empty()` | `.is_empty()` |

            ## Physics bodies and movement

            | Godot 3 | Godot 4 |
            |---|---|
            | `KinematicBody` / `KinematicBody2D` | `CharacterBody3D` / `CharacterBody2D` |
            | `velocity = move_and_slide(velocity, Vector3.UP)` | `velocity = ...` then `move_and_slide()` (no arguments, returns bool) |
            | `move_and_slide_with_snap(...)` | `floor_snap_length` property + `move_and_slide()` |
            | `KinematicCollision` | `KinematicCollision3D` / `KinematicCollision2D` |
            | `RigidBody` / `StaticBody` / `Area` | `RigidBody3D` / `StaticBody3D` / `Area3D` |
            | `CollisionShape` / `RayCast` | `CollisionShape3D` / `RayCast3D` |
            | `get_world()` | `get_world_3d()` |

            ## Nodes renamed

            | Godot 3 | Godot 4 |
            |---|---|
            | `Spatial` | `Node3D` |
            | `translation` (Spatial) | `position` |
            | `MeshInstance` / `Camera` / `Light` | `MeshInstance3D` / `Camera3D` / `Light3D` |
            | `Sprite` | `Sprite2D` |
            | `Position2D` / `Position3D` | `Marker2D` / `Marker3D` |
            | `Particles2D` / `Particles` | `GPUParticles2D` / `GPUParticles3D` |
            | `Light2D` | `PointLight2D` |
            | `YSort` | any `Node2D` with `y_sort_enabled = true` |
            | `TileMap` | `TileMapLayer` (one node per layer; `TileMap` is deprecated) |
            | `VisibilityNotifier` | `VisibleOnScreenNotifier3D` / `...2D` |
            | `Tween` node | `var t := create_tween()` then `t.tween_property(node, "position", to, 0.5)` |
            | `ARVROrigin` etc. | `XROrigin3D` etc. |
            | `VisualServer` / `Physics2DServer` | `RenderingServer` / `PhysicsServer2D` |

            ## Functions renamed

            | Godot 3 | Godot 4 |
            |---|---|
            | `instance()` | `instantiate()` |
            | `get_tree().change_scene("res://x.tscn")` | `get_tree().change_scene_to_file("res://x.tscn")` |
            | `change_scene_to(packed)` | `change_scene_to_packed(packed)` |
            | `deg2rad` / `rad2deg` | `deg_to_rad` / `rad_to_deg` |
            | `rand_range(a, b)` | `randf_range(a, b)` (and `randi_range`) |
            | `stepify(x, s)` | `snapped(x, s)` |
            | `linear_interpolate` | `lerp` |
            | `OS.get_ticks_msec()` | `Time.get_ticks_msec()` |
            | `File.new().open(p, File.READ)` | `FileAccess.open(p, FileAccess.READ)` |
            | `Directory` | `DirAccess` |
            | `to_json(v)` / `parse_json(s)` | `JSON.stringify(v)` / `JSON.parse_string(s)` |
            | `str2var` / `var2str` | `str_to_var` / `var_to_str` |
            | `Engine.editor_hint` | `Engine.is_editor_hint()` |
            | `xform(v)` / `xform_inv(v)` | `transform * v` / `v * transform` (orthonormal only) |

            ## Types and constants

            | Godot 3 | Godot 4 |
            |---|---|
            | `Transform` / `Quat` | `Transform3D` / `Quaternion` |
            | `PoolStringArray` (all `Pool*Array`) | `PackedStringArray` (`Packed*Array`) |
            | `BUTTON_LEFT` | `MOUSE_BUTTON_LEFT` |
            | `event.scancode` / `physical_scancode` | `event.keycode` / `physical_keycode` |
            """#,
            "art-and-style.md": #"""
            # Art and style in Godot 4

            Every setting name and property here was checked against Godot 4.8.

            ## Decide the look first, then set it once

            Ask the user, or infer from their assets, which of these the game is: pixel art
            2D, hi-res 2D, low-poly or stylized 3D, or realistic 3D. Then set the project up
            for that look before writing scenes. Mixed settings, such as smoothed pixel art or
            a sky-lit 3D scene with no environment, are what make a game look "off".

            ## Pixel-art 2D

            - Pick a low base resolution and keep it: e.g. 320×180, 384×216 or 640×360
              (16:9). Project Settings:
              - `display/window/size/viewport_width` / `viewport_height`: the base resolution.
              - `display/window/size/window_width_override` / `window_height_override`: a
                bigger window for desktop (e.g. 1280×720). This is optional.
              - `display/window/stretch/mode = "viewport"`: renders at the base resolution and
                scales up, so the pixels stay crisp. Use `"canvas_items"` for hi-res 2D or
                UI-heavy games.
              - `display/window/stretch/scale_mode = "integer"`: whole-number scaling only,
                so there are no uneven pixels. The default is `"fractional"`.
              - `display/window/stretch/aspect = "keep"` (the default) letterboxes.
            - `rendering/textures/canvas_textures/default_texture_filter = Nearest` (the
              default is Linear, which blurs pixel art). In Godot 4 the filter is a
              CanvasItem setting (`texture_filter`), not an import option.
            - `rendering/2d/snap/snap_2d_transforms_to_pixel = true` stops sprites
              shimmering between pixels (and `snap_2d_vertices_to_pixel` for polygons).
            - Keep one pixel density: all sprites at the same pixels-per-tile (16 or 32).
              Don't scale sprites by non-integers.
            - Camera2D: `zoom` in whole numbers, and `position_smoothing_enabled = true` for
              smooth follow.
            - Depth sorting: put characters and props under a `Node2D` with
              `y_sort_enabled = true`, with each sprite's origin at its feet.
            - Levels: `TileMapLayer` (one node per layer), with a TileSet whose tile size matches
              the art.

            ## Hi-res 2D

            - `stretch/mode = "canvas_items"`, `aspect = "expand"` for different screen
              shapes. Keep the Linear filter and turn on mipmaps only if you zoom out a lot.
            - Light: `PointLight2D` / `DirectionalLight2D` plus `LightOccluder2D`, with
              normal maps through `CanvasTexture`.

            ## 3D: the environment is half the look

            - **The editor's preview sun and sky are NOT in the game.** If the running game
              looks flat or grey while the editor looked fine, the scene has no
              `WorldEnvironment` / `DirectionalLight3D`. Add both to the main scene (the
              editor's "Add Sun to Scene" / "Add Environment to Scene" buttons do it).
            - `WorldEnvironment.environment`, an `Environment`, with:
              - `background_mode = BG_SKY`, with a `Sky` whose `sky_material` is a
                `ProceduralSkyMaterial` (stylized) or `PhysicalSkyMaterial` (realistic).
              - `ambient_light_source = AMBIENT_SOURCE_SKY`.
              - `tonemap_mode`: `TONE_MAPPER_AGX` or `TONE_MAPPER_FILMIC` for natural
                contrast, `TONE_MAPPER_ACES` for punchier colour, and `LINEAR` only for flat
                and unlit styles.
              - `glow_enabled` (soft bloom on bright things), `ssao_enabled` (contact
                shadows), `ssil_enabled`, `sdfgi_enabled` (real-time bounce light, larger
                scenes), and `fog_enabled` / `volumetric_fog_enabled` for depth and mood.
            - `DirectionalLight3D` with `shadow_enabled = true`, angled about 30–60° down, not
              straight overhead.
            - Renderer (`rendering/renderer/rendering_method`): `forward_plus` (desktop,
              every effect), `mobile`, or `gl_compatibility` (web and old GPUs: no SDFGI,
              SSAO, SSIL or volumetric fog, so don't rely on them there).
            - Scale: 1 unit = 1 metre. A person is about 1.8 tall, a door about 2.1. Wrong scale
              breaks lighting, physics and camera feel.

            ## 3D materials and styles

            - `StandardMaterial3D`: `albedo_color` / `albedo_texture`, `roughness` (most
              things 0.6–0.9), `metallic` (0 unless it is bare metal), and a normal map for
              detail.
            - Toon look, with no shader needed: `diffuse_mode = DIFFUSE_TOON`,
              `specular_mode = SPECULAR_TOON`. Add an outline with a second material pass
              (`next_pass`) using cull-front and grow, or a custom spatial shader.
            - Flat or unlit look: `shading_mode = SHADING_MODE_UNSHADED`.
            - Pixel-art textures on 3D models: `texture_filter = TEXTURE_FILTER_NEAREST` on
              the material.
            - Low-poly: a small, consistent palette (one palette texture shared across
              models), flat-shaded normals exported from the modelling tool, and the
              environment doing the mood.
            - Custom shaders: `shader_type spatial;` (3D) or `shader_type canvas_item;`
              (2D), applied through a `ShaderMaterial`.

            ## Consistency checklist (before you say the look is done)

            - One art direction: palette, outline or no outline, filter, and pixel density.
            - Lighting exists in the running game, not only in the editor.
            - Camera framing fits the genre: third-person camera behind and above the
              shoulder (SpringArm3D so it doesn't clip walls), top-down 2D centred, and
              side view with look-ahead in the movement direction.
            - Take a screenshot of the RUNNING game (see `godot-debugging`) and describe it
              back before claiming a visual change worked.
            """#,
            "godot-habits.md": #"""
            # Godot 4 habits: wrong code, right code, why

            Each habit shows code that models write, the fix, and the reason. Every snippet
            was parse-checked on Godot 4.8 (`--check-only`), and the numbers were measured
            headless on Godot 4.8. Prove your own code with the bundled `framerate_check.gd`
            (the same distance at 30, 60 and 144 physics ticks) and `movement_check.gd`.

            ## Frame-rate independence

            ### 1. Rates are per second, times delta

            Wrong:
            ```gdscript
            extends Node2D

            func _process(_delta: float) -> void:
            	position.x += 5   # 5 px per FRAME: 300 px/s at 60 FPS, 720 px/s at 144 FPS
            ```
            Right:
            ```gdscript
            extends Node2D

            const SPEED := 300.0   # px per SECOND

            func _process(delta: float) -> void:
            	position.x += SPEED * delta
            ```
            Why: frames come at different rates on different machines (and the same machine
            under load). Speeds, accelerations and turn rates are per second; multiply them
            by `delta` (seconds since the last call). A jump is an instant change of
            velocity, so `velocity.y = JUMP_VELOCITY` takes no delta.

            ### 2. Acceleration and friction: move_toward with rate * delta

            Wrong:
            ```gdscript
            extends CharacterBody2D

            const MAX_SPEED := 220.0

            func _physics_process(_delta: float) -> void:
            	if Input.is_action_pressed("move_right"):
            		velocity.x += 20          # per frame
            	else:
            		velocity.x *= 0.8         # per frame
            	velocity.x = clampf(velocity.x, -MAX_SPEED, MAX_SPEED)
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            const MAX_SPEED := 220.0      # px/s
            const ACCELERATION := 1800.0  # px/s²: full speed in about 0.12 s
            const FRICTION := 2400.0      # px/s²

            func _physics_process(delta: float) -> void:
            	var axis := Input.get_axis("move_left", "move_right")
            	var rate := ACCELERATION if axis != 0.0 else FRICTION
            	velocity.x = move_toward(velocity.x, axis * MAX_SPEED, rate * delta)
            	move_and_slide()
            ```
            Why: measured with `framerate_check.gd`, the wrong version moved 183, 202 and
            212 px in one second at 30, 60 and 144 Hz (14% apart); the right one moves
            the same distance at every rate. For a decay (drag), use `velocity *= exp(-drag * delta)`
            instead of `velocity *= 0.9`.

            ### 3. Smoothing: lerp weight 1.0 - exp(-k * delta)

            Wrong:
            ```gdscript
            extends Camera3D

            @export var target: Node3D

            func _physics_process(_delta: float) -> void:
            	global_position = global_position.lerp(target.global_position + Vector3(0, 4, 7), 0.1)
            ```
            Right:
            ```gdscript
            extends Camera3D

            @export var target: Node3D
            @export var smoothing := 5.0   # 1/s: 63% of the gap closes in 1/smoothing seconds

            func _physics_process(delta: float) -> void:
            	var goal := target.global_position + Vector3(0, 4, 7)
            	global_position = global_position.lerp(goal, 1.0 - exp(-smoothing * delta))
            ```
            Why: a constant weight closes 10% of the gap per FRAME, so the camera is faster
            at a higher frame rate. Measured over 0.5 s: 7.94 m at 30 Hz, 9.58 m at 60 Hz,
            9.99 m at 144 Hz (21% apart) for the wrong one; 9.18 m at all three for the
            right one. The same rule applies to `lerp_angle`, `slerp`, `Color.lerp` and to
            a constant-weight `lerp(velocity.x, target, 0.1)`.

            ### 4. move_and_slide() already uses delta

            Wrong:
            ```gdscript
            extends CharacterBody3D

            const SPEED := 5.0

            func _physics_process(delta: float) -> void:
            	var input := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
            	velocity = Vector3(input.x, 0.0, input.y) * SPEED * delta   # tiny, and frame-rate dependent
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody3D

            const SPEED := 5.0   # m/s

            func _physics_process(_delta: float) -> void:
            	var input := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
            	velocity = Vector3(input.x, 0.0, input.y) * SPEED
            	move_and_slide()
            ```
            Why: `velocity` is in units per second and `move_and_slide()` multiplies by the
            physics delta itself. Multiplying again made a 5 m/s player crawl 0.17, 0.08
            and 0.03 m in one second at 30, 60 and 144 Hz (the right one: 5 m at each). `move_and_collide(velocity * delta)` is the
            one that needs delta, because it takes a motion, not a velocity.

            ### 5. Count seconds, not frames

            Wrong:
            ```gdscript
            extends CharacterBody2D

            var frames_in_air := 0

            func _physics_process(_delta: float) -> void:
            	frames_in_air = 0 if is_on_floor() else frames_in_air + 1
            	if Input.is_action_just_pressed("jump") and frames_in_air < 6:   # 0.2 s at 30 Hz, 0.04 s at 144 Hz
            		velocity.y = -420.0
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            const COYOTE_TIME := 0.1   # s
            var time_in_air := 0.0

            func _physics_process(delta: float) -> void:
            	time_in_air = 0.0 if is_on_floor() else time_in_air + delta
            	if Input.is_action_just_pressed("jump") and time_in_air < COYOTE_TIME:
            		velocity.y = -420.0
            	move_and_slide()
            ```
            Why: the physics rate is a project setting (`Engine.physics_ticks_per_second`,
            60 by default) and games raise it to 120 or 144. Timers, cooldowns, coyote
            time, invincibility and animation holds are all in seconds.

            ### 6. The right callback for the job

            Wrong:
            ```gdscript
            extends CharacterBody3D

            const MOUSE_SENSITIVITY := 0.003

            func _process(delta: float) -> void:
            	velocity.x = Input.get_axis("move_left", "move_right") * 5.0
            	move_and_slide()   # a physics body moved from the render loop

            func _input(event: InputEvent) -> void:
            	if event is InputEventMouseMotion:
            		rotate_y(-event.relative.x * MOUSE_SENSITIVITY * get_process_delta_time())   # mouse x delta: wrong
            ```
            Right:
            ```gdscript
            extends CharacterBody3D

            const MOUSE_SENSITIVITY := 0.003   # radians per pixel of mouse motion

            func _physics_process(_delta: float) -> void:
            	velocity.x = Input.get_axis("move_left", "move_right") * 5.0
            	move_and_slide()

            func _unhandled_input(event: InputEvent) -> void:
            	if event is InputEventMouseMotion:
            		rotate_y(-event.relative.x * MOUSE_SENSITIVITY)
            ```
            Why: bodies move in `_physics_process` (fixed steps, in sync with collisions);
            visuals that aren't bodies can use `_process`. Mouse motion is already a
            distance (pixels since the last event), so multiplying it by delta makes the
            look speed depend on the frame rate. A gamepad stick IS a rate: stick look uses
            `stick * TURN_SPEED * delta`. Use `_unhandled_input` so UI clicks don't turn the camera.

            ## Game feel (platformers)

            ### 7. Coyote time, jump buffer, variable jump, faster fall

            Wrong:
            ```gdscript
            extends CharacterBody2D

            var gravity: float = ProjectSettings.get_setting("physics/2d/default_gravity")

            func _physics_process(delta: float) -> void:
            	if not is_on_floor():
            		velocity.y += gravity * delta
            	if Input.is_action_just_pressed("jump") and is_on_floor():
            		velocity.y = -420.0
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            const JUMP_VELOCITY := -420.0     # px/s; up is -Y in 2D
            const COYOTE_TIME := 0.1          # s: jump still works just after running off a ledge
            const JUMP_BUFFER_TIME := 0.1     # s: a press just before landing still jumps
            const JUMP_CUT := 0.45            # release while rising: keep 45% of the upward speed
            const FALL_GRAVITY_SCALE := 1.7   # fall faster than you rise

            var gravity: float = ProjectSettings.get_setting("physics/2d/default_gravity")
            var coyote_left := 0.0
            var buffer_left := 0.0

            func _physics_process(delta: float) -> void:
            	coyote_left = COYOTE_TIME if is_on_floor() else maxf(coyote_left - delta, 0.0)
            	if Input.is_action_just_pressed("jump"):
            		buffer_left = JUMP_BUFFER_TIME
            	else:
            		buffer_left = maxf(buffer_left - delta, 0.0)
            	if not is_on_floor():
            		var mult := FALL_GRAVITY_SCALE if velocity.y > 0.0 else 1.0
            		velocity.y += gravity * mult * delta
            	if buffer_left > 0.0 and coyote_left > 0.0:
            		velocity.y = JUMP_VELOCITY
            		buffer_left = 0.0
            		coyote_left = 0.0
            	if Input.is_action_just_released("jump") and velocity.y < 0.0:
            		velocity.y *= JUMP_CUT
            	move_and_slide()
            ```
            Why: the wrong version ignores a jump pressed one frame after leaving a ledge
            or a few frames before landing; players feel that as "the controls ate my
            jump". Measured at 60 Hz (this code with horizontal movement added, and
            `platformer2d_feel.gd`): a jump 5 frames after the ledge works and 20 frames
            after doesn't; a press 5 frames before landing jumps on landing and one 20
            frames before is forgotten; a tap peaks at 30.8 px and a held jump at 93.6 px
            (0.33). The wrong version fails the coyote, buffer and tap checks. Typical values: coyote 0.08-0.15 s, buffer
            0.1-0.15 s, fall gravity x1.5-2.5, jump cut 0.4-0.5, full ground speed in about
            0.1 s with less control in the air. `platformer2d_feel.gd` is the full version.

            ## Cameras

            ### 8. Smooth follow

            Wrong: a `Camera3D` child of the player (it follows rigidly, every bump shakes
            the view), or a constant lerp weight (habit 3).

            Right: `follow_camera_3d.gd`: a camera outside the player (or a child with
            `top_level = true`) that moves with `lerp(goal, 1.0 - exp(-k * delta))`. In 2D,
            Camera2D has smoothing built in:
            ```gdscript
            extends Camera2D

            func _ready() -> void:
            	position_smoothing_enabled = true   # Godot 3 called it smoothing_enabled
            	position_smoothing_speed = 6.0
            ```
            Why: the exp weight covers the same distance per second at any rate (habit 3).

            ### 9. SpringArm3D must not hit the player

            Wrong:
            ```gdscript
            extends CharacterBody3D

            @onready var spring_arm: SpringArm3D = $CameraPivot/SpringArm3D

            func _ready() -> void:
            	spring_arm.spring_length = 4.0   # and nothing else: the arm also collides with this body
            ```
            Right:
            ```gdscript
            extends CharacterBody3D

            const PLAYER_LAYER := 2

            @onready var spring_arm: SpringArm3D = $CameraPivot/SpringArm3D

            func _ready() -> void:
            	spring_arm.spring_length = 4.0
            	spring_arm.add_excluded_object(get_rid())
            	# or: put the player on its own layer and leave it out of the arm's mask
            	collision_layer = 1 << (PLAYER_LAYER - 1)
            	spring_arm.set_collision_mask_value(PLAYER_LAYER, false)
            ```
            Why: a SpringArm3D's mask is layer 1 by default, the same as every body. When
            its sweep crosses the player's own capsule (pivot above the head, camera pitched
            up), the camera snaps in: measured 0.32-0.84 m of a 4 m arm; 4.00 m with either fix.

            ### 10. Camera2D limits are pixels

            Wrong:
            ```gdscript
            extends Camera2D

            @export var level: TileMapLayer

            func _ready() -> void:
            	limit_right = level.get_used_rect().end.x   # that's in CELLS: stops after 50 px, not 50 tiles
            ```
            Right:
            ```gdscript
            extends Camera2D

            @export var level: TileMapLayer

            func _ready() -> void:
            	var used: Rect2i = level.get_used_rect()        # cells
            	var cell: Vector2i = level.tile_set.tile_size   # px per cell
            	limit_left = used.position.x * cell.x
            	limit_top = used.position.y * cell.y
            	limit_right = used.end.x * cell.x
            	limit_bottom = used.end.y * cell.y
            ```
            Why: `limit_left/top/right/bottom` are integer pixels in world space (this
            assumes the TileMapLayer sits at the origin with scale 1; otherwise add its
            position and multiply by its scale). `limit_smoothed = true` eases into them.

            ### 11. Screen shake: trauma squared, decaying per second

            Wrong:
            ```gdscript
            extends Camera2D

            var shaking := false

            func _process(_delta: float) -> void:
            	if shaking:
            		offset += Vector2(randf_range(-4.0, 4.0), randf_range(-4.0, 4.0))   # a random walk: drifts away, never returns
            ```
            Right:
            ```gdscript
            extends Camera2D

            @export var decay := 1.6                       # trauma lost per second
            @export var max_offset := Vector2(18.0, 14.0)  # px at trauma 1
            var trauma := 0.0

            func add_trauma(amount: float) -> void:
            	trauma = clampf(trauma + amount, 0.0, 1.0)

            func _process(delta: float) -> void:
            	trauma = maxf(trauma - decay * delta, 0.0)
            	var shake := trauma * trauma
            	offset = max_offset * shake * Vector2(randf_range(-1.0, 1.0), randf_range(-1.0, 1.0))
            ```
            Why: shake = trauma² makes small hits subtle and big ones strong; decaying in
            seconds makes it last the same at any frame rate; and at trauma 0 the offset is
            exactly the rest value. `screen_shake_2d.gd` (smooth noise, optional roll, keeps
            your own rest offset) returned to exactly (0, 0) after 0.63 s from trauma 1.

            ## Physics setup

            ### 12. Slopes and floor snapping

            Wrong:
            ```gdscript
            extends CharacterBody2D

            func _physics_process(_delta: float) -> void:
            	if Input.is_action_just_pressed("jump") and is_on_floor():
            		floor_snap_length = 0.0   # Godot 3 habit (snap = Vector2.ZERO when jumping); never restored
            		velocity.y = -420.0
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            func _ready() -> void:
            	floor_max_angle = deg_to_rad(50.0)   # steeper than this is a wall (default 45°)
            	floor_snap_length = 12.0             # px (3D: metres, e.g. 0.3): stay on the ground going downhill
            	floor_stop_on_slope = true           # the default: don't slide down while standing still
            	floor_constant_speed = true          # same speed up and down slopes
            ```
            Why: with the default 1 px snap, a body running down a 30° slope at 220 px/s was
            in the air for 124 of 147 frames (so `is_on_floor()` and jumps fail); with 12 px,
            0 frames. Godot 4 skips snapping by itself while the velocity points away from
            the floor, so never zero it to jump. With `floor_stop_on_slope = false` and
            gravity applied every frame, an idle body slid 11.7 px down a 30° slope in
            100 frames; with `true`, 0 px.

            ### 13. One-way platforms

            Wrong:
            ```gdscript
            extends CharacterBody2D

            func _physics_process(_delta: float) -> void:
            	if Input.is_action_pressed("move_down") and Input.is_action_just_pressed("jump"):
            		collision_mask = 0   # drops through the platform AND the solid floor below it
            	move_and_slide()
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            const PLATFORM_LAYER := 3   # one-way platforms only; solid ground stays on layer 1
            const DROP_TIME := 0.25     # s
            var drop_left := 0.0

            func _physics_process(delta: float) -> void:
            	if Input.is_action_pressed("move_down") and Input.is_action_just_pressed("jump") and is_on_floor():
            		drop_left = DROP_TIME
            	drop_left = maxf(drop_left - delta, 0.0)
            	set_collision_mask_value(PLATFORM_LAYER, drop_left == 0.0)
            	move_and_slide()
            ```
            Why: a platform is a StaticBody2D on its own layer whose CollisionShape2D has
            `one_way_collision = true`: bodies pass up through it and land on top (the
            side the shape's local up points to). Verified: a jump went up through a
            platform and landed on it; turning off mask layer 3 for 15 frames dropped the
            body onto the ground below. `one_way_collision` exists only in 2D; in 3D, turn
            the platform's collision off while the player is below it. Raise
            `one_way_collision_margin` (default 1 px) if fast falls pass through.

            ### 14. Collision layer numbers vs bit values

            Wrong:
            ```gdscript
            extends Area2D

            func _ready() -> void:
            	collision_mask = 3   # meant "layer 3"; this is layers 1 AND 2
            ```
            Right:
            ```gdscript
            extends Area2D

            const WORLD := 1
            const PLAYER := 2
            const ENEMIES := 3

            func _ready() -> void:
            	collision_layer = 0
            	set_collision_layer_value(ENEMIES, true)   # what this object IS
            	collision_mask = 0
            	set_collision_mask_value(PLAYER, true)     # what it detects or bumps into
            	set_collision_mask_value(WORLD, true)
            	# the same with bit values: layer N is the bit 1 << (N - 1)
            	collision_mask = (1 << (PLAYER - 1)) | (1 << (WORLD - 1))   # = 2 | 1 = 3
            ```
            Why: `collision_layer` and `collision_mask` are bit fields: layer 1 is 1, layer
            2 is 2, layer 3 is 4, layer N is `1 << (N - 1)`. Verified: `collision_layer = 3`
            turns on layers 1 and 2, and `set_collision_mask_value(3, true)` on a default
            body gives mask 5. An Area2D's `body_entered` fires only when its mask includes
            the body's layer. Name the layers in Project Settings > Layer Names.

            ## Architecture

            ### 15. Call down, signal up

            Wrong:
            ```gdscript
            extends CharacterBody2D

            var health := 10

            func take_damage(amount: int) -> void:
            	health -= amount
            	get_node("/root/Main/HUD/HealthLabel").text = str(health)   # breaks when the scene tree changes
            ```
            Right (the player only announces):
            ```gdscript
            extends CharacterBody2D

            signal health_changed(new_health: int)

            var health := 10

            func take_damage(amount: int) -> void:
            	health = maxi(health - amount, 0)
            	health_changed.emit(health)
            ```
            Right (the parent that owns both wires them):
            ```gdscript
            extends Node

            @onready var player: CharacterBody2D = $Player
            @onready var health_label: Label = $HUD/HealthLabel

            func _ready() -> void:
            	player.health_changed.connect(_on_player_health_changed)

            func _on_player_health_changed(new_health: int) -> void:
            	health_label.text = str(new_health)
            ```
            Why: a node may call methods on its children (down) and emits signals for its
            parent (up); it never reaches up or sideways with `get_parent()` chains or
            absolute paths. Then a scene runs on its own and can move in the tree. For
            truly global events use an autoload "event bus" with signals.

            ### 16. A Resource is shared by everything that loads it

            ```gdscript
            class_name EnemyStats
            extends Resource

            @export var max_health: int = 10
            @export var speed: float = 80.0
            ```
            Wrong:
            ```gdscript
            extends CharacterBody2D

            @export var stats: EnemyStats   # the same enemy_stats.tres on every enemy

            func take_damage(amount: int) -> void:
            	stats.max_health -= amount   # every enemy using that file loses health
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            @export var stats: EnemyStats
            var health: int   # per-instance state lives on the node

            func _ready() -> void:
            	health = stats.max_health
            	# If the resource itself must change per enemy, give this one its own copy:
            	# stats = stats.duplicate() as EnemyStats   (duplicate(true) also copies sub-resources)

            func take_damage(amount: int) -> void:
            	health = maxi(health - amount, 0)
            ```
            Why: Godot caches resources: two `load("res://enemy_stats.tres")` calls return
            the same object (verified), and every scene that references the file shares it.
            Keep the resource as read-only data, call `duplicate()`, or tick "Local to
            Scene" (`resource_local_to_scene`) so each instanced scene gets its own copy.

            ### 17. Saving keeps types (JSON doesn't)

            Wrong:
            ```gdscript
            extends Node

            func save(player: Node2D, coins: int) -> void:
            	var file := FileAccess.open("user://save.json", FileAccess.WRITE)
            	file.store_string(JSON.stringify({"position": player.position, "coins": coins}))

            func load_save(player: Node2D) -> int:
            	var data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("user://save.json"))
            	player.position = data["position"]   # the String "(3.5, -2.0)" now: error
            	return data["coins"]                 # 12.0, a float
            ```
            Right:
            ```gdscript
            extends Node

            const SAVE_PATH := "user://save.dat"

            func save(player: Node2D, coins: int) -> void:
            	var file := FileAccess.open(SAVE_PATH, FileAccess.WRITE)
            	file.store_var({"position": player.position, "coins": coins})

            func load_save(player: Node2D) -> int:
            	if not FileAccess.file_exists(SAVE_PATH):
            		return 0
            	var file := FileAccess.open(SAVE_PATH, FileAccess.READ)
            	var data: Dictionary = file.get_var()   # never get_var(true): that decodes objects
            	player.position = data.get("position", Vector2.ZERO)
            	return data.get("coins", 0)
            ```
            Why: verified: a JSON round trip turned `Vector2(3.5, -2)` into the String
            "(3.5, -2.0)" and `12` into `12.0`. `store_var`/`get_var` kept Vector2, int,
            float, Color, `Array[String]` and Vector2i keys. Other type-safe options:
            `var_to_str`/`str_to_var` (readable text), `ConfigFile` (settings:
            `set_value(section, key, value)`, `save(path)`), or `JSON.from_native(data)`
            with `JSON.to_native(...)` if it must be JSON. Save to `user://`, never
            `res://` (read-only in an exported game). `save_game.gd` is a full autoload.

            ### 18. State machines: enum + match, with hysteresis

            Wrong:
            ```gdscript
            extends CharacterBody2D

            @export var player: Node2D
            var chasing := false

            func _physics_process(_delta: float) -> void:
            	chasing = global_position.distance_to(player.global_position) < 150.0   # flickers at 150
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            enum State { IDLE, CHASE }

            const CHASE_START := 150.0   # px: start chasing inside this
            const CHASE_STOP := 220.0    # px: give up only beyond this
            const SPEED := 90.0

            @export var player: Node2D
            var state: State = State.IDLE

            func _physics_process(_delta: float) -> void:
            	var dist := global_position.distance_to(player.global_position)
            	match state:
            		State.IDLE:
            			velocity = Vector2.ZERO
            			if dist < CHASE_START:
            				state = State.CHASE
            		State.CHASE:
            			velocity = global_position.direction_to(player.global_position) * SPEED
            			if dist > CHASE_STOP:
            				state = State.IDLE
            	move_and_slide()
            ```
            Why: with one threshold, an enemy at the edge switches state every frame
            (animations restart, sounds stutter). Two thresholds (or a minimum time in a
            state, counted in seconds) give it hysteresis. An `enum` plus `match` keeps
            every state's code in one place; for big machines use one node per state.

            ### 19. Cooldowns: a Timer or seconds

            Wrong:
            ```gdscript
            extends Node2D

            var cooldown := 0

            func _physics_process(_delta: float) -> void:
            	if cooldown > 0:
            		cooldown -= 1   # frames: 0.25 s at 60 Hz, 0.1 s at 144 Hz
            	if Input.is_action_pressed("fire") and cooldown == 0:
            		shoot()
            		cooldown = 15

            func shoot() -> void:
            	pass
            ```
            Right (seconds):
            ```gdscript
            extends Node2D

            const FIRE_COOLDOWN := 0.25   # s
            var cooldown_left := 0.0

            func _physics_process(delta: float) -> void:
            	cooldown_left = maxf(cooldown_left - delta, 0.0)
            	if Input.is_action_pressed("fire") and cooldown_left == 0.0:
            		shoot()
            		cooldown_left = FIRE_COOLDOWN

            func shoot() -> void:
            	pass
            ```
            Right (a Timer child with `one_shot = true`):
            ```gdscript
            extends Node2D

            @onready var cooldown: Timer = $Cooldown

            func _physics_process(_delta: float) -> void:
            	if Input.is_action_pressed("fire") and cooldown.is_stopped():
            		shoot()
            		cooldown.start(0.25)

            func shoot() -> void:
            	pass
            ```
            Why: frame counters change length with the frame rate (habit 5). Avoid
            `await get_tree().create_timer(0.25).timeout` inside `_physics_process` for
            cooldowns: every frame starts another waiting coroutine.

            ## Typed GDScript

            ### 20. Types on variables, parameters and returns

            Wrong:
            ```gdscript
            extends CharacterBody2D

            var speed = 200
            var target

            func take_damage(amount):
            	speed -= amount
            ```
            Right:
            ```gdscript
            extends CharacterBody2D

            var speed: float = 200.0
            var target: Node2D
            var direction := Vector2.ZERO          # := infers Vector2
            var enemies: Array[Node2D] = []
            var scores: Dictionary[String, int] = {}

            func take_damage(amount: int) -> void:
            	speed -= amount

            func get_speed() -> float:
            	return speed
            ```
            Why: types catch mistakes when the script loads instead of mid-game, make the
            editor's completion work, and run faster. Pitfalls: `var speed := 200` is an
            int, so `speed = 150.5` stores 150 (write `200.0`); `var hp := data["hp"]` doesn't
            parse because a Dictionary value has no known type (write `var hp: int = data["hp"]`);
            `5 / 2` is 2 (write `5 / 2.0`). To enforce types, set Project Settings > Debug >
            GDScript > Untyped Declaration to Error.
            """#
        ]
    )

    // MARK: - game-feel

    static let gameFeel = BuiltinSkill(
        slug: "game-feel",
        skillMarkdown: #"""
            ---
            name: game-feel
            description: >-
              Use when making a game's controls, camera or feedback feel good: tuning a
              platformer or shooter (acceleration, jumps, coyote time, camera smoothing,
              screen shake, hit-stop), or reviewing how a Godot 4 game feels. The numbers
              that matter, Godot 4 code, and a review procedure.
            ---

            # Goal

            A game that feels responsive, fair and readable, built from the "3Cs"
            (**character**, **camera**, **controls**) plus **juice** (the feedback that
            makes actions land). Give the user concrete numbers, the reason for each, and
            Godot 4 code, then prove what Godot can prove and say plainly what needs a
            playtest.

            `read_file` the bundled `reference.md` for the full catalog (about 100 notes by
            topic, each with its number, why and a Godot 4 way to do it, most with a snippet
            that parses on Godot 4.8). Use the `godot-4-gameplay` skill alongside this one
            for directions, input setup and Godot 3 to 4 renames.

            # The numbers that matter

            Starting values, not laws: tune them by playing. "Godot task" means Periscope's
            Godot suite has a task that proves the pattern on Godot 4 (with its own numbers
            and scene).

            | What | Starting value | Why |
            |---|---|---|
            | Time to top speed | 0.05-0.25 s | slower reads as lag, instant as stiff |
            | Deceleration | 1.5-3x acceleration | sliding to a stop feels like ice |
            | Air control | 50-80% of ground acceleration | keeps the arc, still correctable |
            | Coyote time | 0.08-0.15 s (0.1), closed on jump | players jump a few frames late (Godot task `coyote_time_2d`) |
            | Jump buffer | about 0.1 s, fresh press only | players press a few frames early (`jump_buffer_2d`) |
            | Variable jump | halve upward speed on release | tap = short hop (`variable_jump_2d`) |
            | Fall gravity | 1.5-3x while falling | less floaty (`variable_jump_2d`) |
            | Jump from design | gravity = 2h/t², speed = 2h/t, t 0.3-0.5 s | tune height and hang time directly |
            | Camera smoothing | weight `1 - exp(-k * delta)`, k 4-10 | same at any frame rate (`camera_follow_smooth`) |
            | Camera deadzone / look-ahead | 10-30% / 10-25% of the screen | no jiggle; see what's coming |
            | Screen shake | trauma² on the offset, decay per second | fades smoothly, any fps (`screen_shake`) |
            | Third-person camera | never inside walls (SpringArm3D) | walls hide the action (`springarm_no_clip`) |
            | 2D camera limits | from the level's used rect × tile size | never show the void (`camera2d_limits`) |
            | Field of view | 3rd person 60-75° vertical; 1st person 70-80° vertical + slider | Godot's `fov` is vertical by default |
            | Pitch clamp | about ±89° | the view never flips (`mouselook_clamp`) |
            | Hit-stop | 2-6 frames | impacts feel heavy |
            | Hit flash / i-frames | 2-6 frames / 0.5-1.5 s | hits are clear; no cascades |
            | Enemy telegraph | 0.3-1 s wind-up | dodging is skill, not luck |
            | Stick deadzone | 0.1-0.25, radial (`Input.get_vector`) | smooth diagonals |
            | Retry after death | under 1 s (precision games) | waiting turns failure into frustration |
            | Flashing | at most 3 full-screen flashes per second | photosensitive players |

            Frame-rate independence underlies most of these: scale every per-second change
            by delta, count timers in game seconds (`framerate_independent_2d`,
            `cooldown_timer`), and never multiply mouse motion by delta (it is already a
            distance; stick look is a rate and needs delta).

            # Godot 4 patterns

            A platformer core with the feel pieces wired together (side view, 2D, up is -Y).
            It parses on Godot 4.8 and passes every check of Periscope's `platformer2d`
            task (falls and lands, stands still, jumps, no jump in mid-air, runs both ways):

            ```gdscript
            extends CharacterBody2D
            ## Platformer feel core: acceleration and friction, air control, coyote time, jump buffer,
            ## variable jump height, heavier fall, fall cap. Every change is scaled by delta.

            const MAX_SPEED := 220.0
            const ACCELERATION := 1800.0       # full speed in about 0.12 s
            const FRICTION := 3000.0           # stops faster than it starts
            const AIR_CONTROL := 0.65
            const JUMP_HEIGHT := 96.0
            const TIME_TO_APEX := 0.38
            const FALL_MULTIPLIER := 2.0
            const MAX_FALL_SPEED := 900.0
            const COYOTE_TIME := 0.1
            const JUMP_BUFFER := 0.1

            var jump_velocity := -2.0 * JUMP_HEIGHT / TIME_TO_APEX
            var jump_gravity := 2.0 * JUMP_HEIGHT / (TIME_TO_APEX * TIME_TO_APEX)
            var coyote_left := 0.0
            var buffer_left := 0.0


            func _physics_process(delta: float) -> void:
            	coyote_left = COYOTE_TIME if is_on_floor() else coyote_left - delta
            	buffer_left -= delta
            	if Input.is_action_just_pressed("jump"):
            		buffer_left = JUMP_BUFFER
            	if not is_on_floor():
            		var g := jump_gravity * (FALL_MULTIPLIER if velocity.y > 0.0 else 1.0)
            		velocity.y = minf(velocity.y + g * delta, MAX_FALL_SPEED)
            	if buffer_left > 0.0 and coyote_left > 0.0:
            		velocity.y = jump_velocity
            		buffer_left = 0.0
            		coyote_left = 0.0
            	if Input.is_action_just_released("jump") and velocity.y < 0.0:
            		velocity.y *= 0.5
            	var input_x := Input.get_axis("move_left", "move_right")
            	var accel := ACCELERATION if is_on_floor() else ACCELERATION * AIR_CONTROL
            	if input_x == 0.0:
            		velocity.x = move_toward(velocity.x, 0.0, FRICTION * delta)
            	else:
            		velocity.x = move_toward(velocity.x, input_x * MAX_SPEED, accel * delta)
            	move_and_slide()
            ```

            Trauma screen shake on a Camera2D (the HUD lives on a CanvasLayer, so it never
            shakes), with the accessibility setting built in:

            ```gdscript
            extends Camera2D
            ## Shake strength is trauma squared; trauma decays per second; only the offset moves.

            const MAX_OFFSET := Vector2(24, 18)
            const DECAY := 1.5

            var trauma := 0.0
            var shake_setting := 1.0           # 0..1 from the options menu


            func add_trauma(amount: float) -> void:
            	trauma = minf(trauma + amount * shake_setting, 1.0)


            func _process(delta: float) -> void:
            	trauma = maxf(trauma - DECAY * delta, 0.0)
            	var strength := trauma * trauma
            	offset = MAX_OFFSET * strength * Vector2(randf_range(-1.0, 1.0), randf_range(-1.0, 1.0))
            ```

            Hit-stop that works even though the time scale is 0 (the timer ignores it):

            ```gdscript
            extends Node


            func hit_stop(duration: float = 0.06) -> void:
            	Engine.time_scale = 0.0
            	await get_tree().create_timer(duration, true, false, true).timeout
            	Engine.time_scale = 1.0
            ```

            # Prove it with Godot, and say what needs a playtest

            1. **Parse check** every script you write:
               `<godot> --headless --path <project> --check-only --script res://player.gd`
            2. **Directions**: run the `godot-4-gameplay` skill's `movement_check.gd` on the
               player (WASD from the camera's point of view, 2D up is -Y, jump and land).
            3. **Feel patterns**: Periscope's Godot suite has tasks that measure them on a
               real Godot: `coyote_time_2d`, `jump_buffer_2d`, `variable_jump_2d`,
               `framerate_independent_2d`, `camera_follow_smooth`, `screen_shake`,
               `springarm_no_clip`, `camera2d_limits`, `slope_3d`, `collision_layers`,
               `one_way_platform_2d`, `cooldown_timer`, `state_machine_enemy`,
               `move3d_camera_relative`, `move2d_topdown`, `mouselook_clamp`,
               `face_movement_3d`. List them with `python -m periscope.packs godot tasks`
               and run one with `python -m periscope.packs godot run TASK FILE.gd`. Each
               task's prompt fixes its own numbers and scene, so it checks a script written
               for that prompt: use it to prove a pattern works on Godot 4 (and to check a
               model's answer), not to grade the user's own script, whose numbers differ.
            4. **Needs a playtest** (Godot can't judge these, so never claim them as
               verified): how heavy or snappy the movement feels, air control and apex hang,
               camera comfort (deadzone, look-ahead, FOV, motion sickness), how much shake,
               hit-stop and squash is right, whether telegraphs and silhouettes read,
               difficulty and pacing, input latency on the user's hardware, and smoothness
               at their refresh rate. Tell the user what to try and what to look for. A
               debug Label that prints velocity and the timers, or counting frames in a
               60 fps screen recording, turns "feels late" into a number.

            # Review my game

            1. Ask what the game is (genre, 2D or 3D, keyboard or gamepad) and the feel the
               user wants (tight and precise, or weighty and deliberate).
            2. Read the player, camera and input code. Write down every feel number you find
               (speeds, accelerations, gravity, timers, smoothing, shake) and note where code
               uses frames, fixed lerp weights or Godot 3 APIs.
            3. Go through the checklist topic by topic, the 3Cs first, then juice,
               readability, physics, performance, levels and accessibility. Periscope prints
               it (`python -m periscope.packs game-feel checklist --topic camera`, or GET
               `/packs/game-feel/checklist?topic=camera&format=text` with the `periscope`
               tool; leave the topic out for all of it); `reference.md` has the same items
               with the numbers. An item marked `[Godot: task]` names the suite task that proves the
               pattern; that task won't grade this game's script (its numbers and scene
               differ), so compare the code with the pattern instead. Mark each item pass,
               fail, or needs a playtest, with the number found and the target.
            4. Give the 3-5 changes that will improve the feel most, each with the Godot 4
               code, smallest first. Parse-check them, and run the matching suite task on a
               script written to its prompt when the user wants proof the pattern works.
            5. End with the playtest list from step 4 of the previous section, tailored to
               this game.

            If the user keeps the "Game feel & 3Cs" knowledge pack (Periscope seeds it with
            `python -m periscope.packs seed-game-feel`), its confirmed notes also reach
            their local models through retrieval; the notes Godot checked are confirmed
            already, and the rest wait for the user's review.
            """#,
        files: [
            "reference.md": #"""
            # Game feel and the 3Cs: reference

            104 notes on how a game feels to play, each with the number that matters, why it matters, and how to do it in Godot 4. Generated from Periscope's game-feel catalog (`periscope/packs/game_feel.py`); edit the catalog, not this file.

            Confidence: **measured**: follows from the maths, or a Godot task measures it; **convention**: what designers widely do; the numbers are the usual choices, not laws; **rule-of-thumb**: a starting value to tune by playing.

            24 notes name a Godot suite task that proves the pattern on Godot 4. `python -m periscope.packs godot run TASK FILE.gd` grades a script written to that task's prompt; the task fixes its own numbers, scene and names, so it won't grade a game's own script. 86 notes have a snippet; snippets assume the declarations shown with them.

            Topics: [Character](#character), [Camera](#camera), [Controls](#controls), [Feedback and juice](#feedback-and-juice), [Readability](#readability), [Physics setup](#physics-setup), [Performance feel](#performance-feel), [Level and difficulty](#level-and-difficulty), [Accessibility](#accessibility).

            ## Character

            How the player's avatar moves: acceleration, jumps, and the forgiveness that makes them feel fair.

            - **Time to top speed** (rule-of-thumb). A responsive action or platformer character reaches full speed in roughly 0.05-0.25 s (3-15 frames at 60 fps), because players read a longer ramp as lag and an instant start as stiff and twitchy.
              Godot 4: Accelerate with `move_toward` scaled by delta and pick ACCELERATION = MAX_SPEED / time_to_top_speed.
              Assumes: `const MAX_SPEED := 300.0`; `const ACCELERATION := 1500.0`; `var input_x := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              velocity.x = move_toward(velocity.x, input_x * MAX_SPEED, ACCELERATION * delta)
              ```
            - **Deceleration** (rule-of-thumb). Let the character stop faster than it starts (deceleration about 1.5-3x the acceleration, stopping in 0.03-0.15 s), because a long slide after the key is released makes small platforms feel like ice.
              Godot 4: Use a separate FRICTION constant when there is no input and move the speed toward zero with it.
              Assumes: `const FRICTION := 3000.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              velocity.x = move_toward(velocity.x, 0.0, FRICTION * delta)
              ```
            - **Turning around** (rule-of-thumb). When the input points against the current velocity, use a stronger turn-around deceleration (about 2-4x the normal acceleration, or an instant flip), so reversing direction feels snappy instead of skidding.
              Godot 4: Pick the rate by comparing the input with the velocity before calling `move_toward`.
              Assumes: `const ACCELERATION := 1500.0`; `const TURN_ACCELERATION := 4500.0`; `var input_x := 0.0`
              ```gdscript
              var rate := TURN_ACCELERATION if input_x * velocity.x < 0.0 else ACCELERATION
              ```
            - **Air control** (rule-of-thumb). Give the character less horizontal acceleration in the air than on the ground (commonly 50-80% of it), so jumps keep their arc and commitment but can still be corrected mid-air.
              Godot 4: Choose the acceleration from `is_on_floor()` each physics frame.
              Assumes: `const ACCELERATION := 1500.0`; `const AIR_CONTROL := 0.65`
              ```gdscript
              var accel := ACCELERATION if is_on_floor() else ACCELERATION * AIR_CONTROL
              ```
            - **Coyote time** (convention; Godot task `coyote_time_2d`). Coyote time lets the player still jump for about 0.08-0.15 s (5-9 frames at 60 fps; 0.1 s is typical) after running off a ledge, because players press jump from what they see, a few frames after the edge has passed.
              Godot 4: Keep a timer that refills to COYOTE_TIME while `is_on_floor()` and counts down by delta in the air, and allow the jump while it is above zero.
              Assumes: `const COYOTE_TIME := 0.1`; `var coyote_left := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              if is_on_floor(): coyote_left = COYOTE_TIME
              else: coyote_left -= delta
              ```
            - **Coyote time is one jump** (measured; Godot task `coyote_time_2d`). Close the coyote window the moment the player jumps (set the timer to 0), otherwise a second press inside the same 0.1 s gives a free double jump.
              Godot 4: Zero the timer in the same branch that sets the jump velocity.
              Assumes: `const JUMP_VELOCITY := -400.0`; `var coyote_left := 0.0`
              ```gdscript
              if Input.is_action_just_pressed("jump") and coyote_left > 0.0:
              	velocity.y = JUMP_VELOCITY
              	coyote_left = 0.0
              ```
            - **Jump buffering** (convention; Godot task `jump_buffer_2d`). Jump buffering remembers a jump press for about 0.1 s (0.08-0.15 s) and jumps on landing, because players often press a few frames before touching the ground and a dropped press feels like the game ignored them.
              Godot 4: Set a buffer timer on `Input.is_action_just_pressed("jump")`, count it down by delta, and jump when `is_on_floor()` while it is above zero.
              Assumes: `const JUMP_BUFFER := 0.1`; `const JUMP_VELOCITY := -400.0`; `var buffer_left := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              if Input.is_action_just_pressed("jump"): buffer_left = JUMP_BUFFER
              buffer_left -= delta
              if is_on_floor() and buffer_left > 0.0: velocity.y = JUMP_VELOCITY
              ```
            - **A buffered jump needs a fresh press** (measured; Godot task `jump_buffer_2d`). Fill the jump buffer only from a new press and let it expire after its 0.1 s or so, so holding the button doesn't bunny-hop on every landing and a press from long before the landing doesn't fire a jump the player no longer wants.
              Godot 4: Fill it on `Input.is_action_just_pressed` (not `Input.is_action_pressed`) and clear it when the jump happens or the time runs out.
            - **Variable jump height** (convention; Godot task `variable_jump_2d`). Releasing jump while still rising should cut the upward speed (halving it is common), so a quick tap gives a clearly lower hop than a held jump (under 70% of its height) and players pick the jump size by feel.
              Godot 4: Halve the upward velocity on release while it is still negative (rising in 2D).
              ```gdscript
              if Input.is_action_just_released("jump") and velocity.y < 0.0:
              	velocity.y *= 0.5
              ```
            - **Faster fall** (convention; Godot task `variable_jump_2d`). Use about 1.5-3x gravity while falling, so the jump's arc is quick at the end instead of floaty, because players feel the descent more than the rise and a slow fall wastes their time.
              Godot 4: Scale gravity by a FALL_MULTIPLIER when the vertical velocity points down (+y in 2D) before adding it.
              Assumes: `const FALL_MULTIPLIER := 2.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              var g_scale := FALL_MULTIPLIER if velocity.y > 0.0 else 1.0
              velocity += get_gravity() * g_scale * delta
              ```
            - **Jump from height and time** (measured). Derive gravity and jump speed from the jump height h and the time to the apex t that you want (gravity = 2h/t², launch speed = 2h/t; t is often 0.3-0.5 s), so designers tune height and hang time directly instead of guessing two coupled numbers.
              Godot 4: Compute both once from two design constants; the launch speed is negative because up is -y in 2D.
              Assumes: `const JUMP_HEIGHT := 96.0`; `const TIME_TO_APEX := 0.4`
              ```gdscript
              var jump_gravity := 2.0 * JUMP_HEIGHT / (TIME_TO_APEX * TIME_TO_APEX)
              var jump_velocity := -2.0 * JUMP_HEIGHT / TIME_TO_APEX
              ```
            - **Apex hang** (rule-of-thumb). Briefly lower gravity near the top of a held jump (about 0.5x while the vertical speed is within roughly 10-20% of the launch speed), so the apex hangs for a moment and the player has time to aim the landing.
              Godot 4: Scale gravity down while jump is held and the absolute vertical speed is under an APEX_BAND threshold.
              Assumes: `const APEX_BAND := 60.0`
              ```gdscript
              var apex_scale := 0.5 if absf(velocity.y) < APEX_BAND and Input.is_action_pressed("jump") else 1.0
              ```
            - **Terminal velocity** (rule-of-thumb). Cap the fall speed (often around 1-2x the jump's launch speed), so long falls stay readable and controllable and the character can't tunnel through thin floors at high speed.
              Godot 4: Clamp the vertical speed after adding gravity (+y is down in 2D).
              Assumes: `const MAX_FALL_SPEED := 700.0`
              ```gdscript
              velocity.y = minf(velocity.y, MAX_FALL_SPEED)
              ```
            - **Corner correction** (rule-of-thumb). When a rising jump clips a ceiling corner by only a few pixels (about 2-8 px, or 10-25% of the character's width), nudge the character sideways and keep the jump, because a head-bonk on an edge the player barely touched feels unfair.
              Godot 4: Probe the upward move with `test_move` and, if it hits, try it again shifted a few pixels sideways and move there when that one is free.
              Assumes: `const NUDGE := 4.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              var up_move := Vector2(0, velocity.y * delta)
              if velocity.y < 0.0 and test_move(global_transform, up_move) and not test_move(global_transform.translated(Vector2(NUDGE, 0)), up_move):
              	position.x += NUDGE
              ```
            - **Ledge forgiveness** (rule-of-thumb). When the character's feet arrive just below a platform's lip (within about 4-8 px, roughly a step's height), lift it onto the ledge instead of letting it slide down the wall, because missing by a sliver feels like the game cheated.
              Godot 4: When moving into a wall while falling, `test_move` the body raised by STEP_HEIGHT and, if that move is free, shift `position.y` up by it.
            - **Instant response** (convention). Core actions should respond on the frame of the press or the next one (input-to-screen latency under about 100 ms feels immediate; each extra frame is felt in precise games), so jumps and dodges start without a wind-up.
              Godot 4: Read the press in `_physics_process` and set the velocity before `move_and_slide()` in that same call; the animation follows the movement, not the other way round.
              Assumes: `const JUMP_VELOCITY := -400.0`
              ```gdscript
              if Input.is_action_just_pressed("jump") and is_on_floor():
              	velocity.y = JUMP_VELOCITY
              move_and_slide()
              ```
            - **Camera-relative movement** (measured; Godot task `move3d_camera_relative`). In a third-person or isometric 3D game, WASD must move relative to the camera (forward is where the camera looks, flattened onto the ground), because players steer by what they see and body- or world-relative movement turns inverted as soon as the camera rotates 90-180°.
              Godot 4: Rotate the input vector by the camera pivot's yaw only.
              Assumes: `var pivot: Node3D`; `var input := Vector2.ZERO`
              ```gdscript
              var dir := Basis(Vector3.UP, pivot.global_rotation.y) * Vector3(input.x, 0, input.y)
              ```
            - **Diagonal speed** (measured; Godot task `move2d_topdown`). Normalise or clamp the movement input so diagonals aren't about 41% faster (√2 ≈ 1.41) than straight lines, which players notice and exploit.
              Godot 4: `Input.get_vector("move_left", "move_right", "move_up", "move_down")` already limits the length to 1 and applies a round deadzone.
              Assumes: `const SPEED := 200.0`
              ```gdscript
              velocity = Input.get_vector("move_left", "move_right", "move_up", "move_down") * SPEED
              ```
            - **Facing the movement** (convention; Godot task `face_movement_3d`). Turn the character's visible model to face the direction it moves, finishing the turn within about 0.5 s, and keep that facing when it stops, so the player always reads where the character is heading.
              Godot 4: Rotate the Model child, not the body, to the yaw `atan2(-dir.x, -dir.z)` (a model's front is -Z in Godot), and only while there is movement input, so it keeps its facing at rest.
              Assumes: `var model: Node3D`; `var dir := Vector3.FORWARD`
              ```gdscript
              if dir.length_squared() > 0.01:
              	model.rotation.y = atan2(-dir.x, -dir.z)
              ```
            - **Smooth turning** (rule-of-thumb). Ease the model's turn over roughly 0.1-0.2 s instead of snapping, with a frame-rate-independent weight (1 - exp(-k * delta), k about 15-30 per second), because a snap reads as a glitch and a fixed weight per frame turns twice as fast at 120 fps as at 60 fps.
              Godot 4: Use `lerp_angle`, which takes the short way round, with the weight `1.0 - exp(-TURN_SPEED * delta)`.
              Assumes: `const TURN_SPEED := 20.0`; `var model: Node3D`; `var dir := Vector3.FORWARD`; `var delta := 1.0 / 60.0`
              ```gdscript
              model.rotation.y = lerp_angle(model.rotation.y, atan2(-dir.x, -dir.z), 1.0 - exp(-TURN_SPEED * delta))
              ```

            ## Camera

            Following, framing, smoothing and shake.

            - **Frame-rate-independent smoothing** (measured; Godot task `camera_follow_smooth`). Smooth a follow camera with the weight 1 - exp(-k * delta) (k about 4-10 per second), because a fixed lerp weight per frame such as 0.1 follows twice as fast at 120 fps as at 60 fps.
              Godot 4: Lerp toward the goal with that weight each frame; Camera2D's own `position_smoothing_speed` uses speed × delta, close to it at normal speeds but not exact, and Camera3D has no smoothing of its own.
              Assumes: `const SMOOTH_SPEED := 6.0`; `var goal := Vector3.ZERO`; `var delta := 1.0 / 60.0`
              ```gdscript
              global_position = global_position.lerp(goal, 1.0 - exp(-SMOOTH_SPEED * delta))
              ```
            - **Camera deadzone** (convention). Give a follow camera a deadzone (a central box, often 10-30% of the screen, where the player moves without the camera moving), so small corrections and idle animation don't jiggle the whole view.
              Godot 4: Camera2D has one built in: enable `drag_horizontal_enabled` and `drag_vertical_enabled` and set the margins (0 is the centre, 1 the screen edge).
              ```gdscript
              drag_horizontal_enabled = true
              drag_left_margin = 0.2
              drag_right_margin = 0.2
              ```
            - **Look-ahead** (rule-of-thumb). Lead the camera in the direction of movement (about 10-25% of the screen width), easing it over roughly 0.3-1 s when the direction changes, so the player sees more of what's coming than of what's behind.
              Godot 4: Ease Camera2D's `offset.x` toward facing × LOOK_AHEAD with an exp-based weight.
              Assumes: `const LOOK_AHEAD := 160.0`; `const LOOK_SPEED := 3.0`; `var facing := 1.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              offset.x = lerpf(offset.x, facing * LOOK_AHEAD, 1.0 - exp(-LOOK_SPEED * delta))
              ```
            - **Vertical camera lag in platformers** (rule-of-thumb). In a side-view platformer, follow closely horizontally but move the camera vertically only when the player lands on a new height or leaves a tall band (vertical drag margins of about 0.3-0.5), so every jump doesn't bob the whole screen.
              Godot 4: Update the camera's target height only while `is_on_floor()`, or use Camera2D's `drag_vertical_enabled` with large top and bottom margins.
              Assumes: `var camera_target_y := 0.0`
              ```gdscript
              if is_on_floor(): camera_target_y = global_position.y
              ```
            - **The camera never clips through walls** (convention; Godot task `springarm_no_clip`). A third-person camera must never end up inside or behind level geometry: pull it in toward the player at once when something blocks the view and ease it back out over about 0.2-1 s when clear, because a wall filling the screen hides exactly what the player needs to see.
              Godot 4: Put the Camera3D under a `SpringArm3D` (`spring_length` = the full distance) and keep the player's own shapes out of its cast with `add_excluded_object(get_rid())` or its `collision_mask`.
              Assumes: `var spring_arm: SpringArm3D`
              ```gdscript
              spring_arm.spring_length = 4.0
              spring_arm.add_excluded_object(get_rid())
              ```
            - **Camera limits** (measured; Godot task `camera2d_limits`). Clamp a 2D camera to the level's bounds, so it never shows the empty space outside the level, which breaks the illusion and gives away where the level ends.
              Godot 4: Set Camera2D's `limit_left`, `limit_top`, `limit_right` and `limit_bottom` from the TileMapLayer's `get_used_rect()` times the tile size (the rect is in cells, the limits in pixels).
              Assumes: `var ground: TileMapLayer`
              ```gdscript
              var used := ground.get_used_rect()
              var cell := ground.tile_set.tile_size
              limit_left = used.position.x * cell.x
              ```
            - **Field of view** (rule-of-thumb). Third-person games commonly use about 60-75° of vertical field of view and first-person PC games about 70-80° vertical (about 102-112° horizontal at 16:9) with a slider, because a narrow view close to the camera makes some players motion-sick and a very wide one stretches the edges.
              Godot 4: Camera3D's `fov` is vertical by default (`keep_aspect` is `Camera3D.KEEP_HEIGHT`); Godot's default of 75 is about 107° horizontal at 16:9.
              ```gdscript
              fov = 75.0
              keep_aspect = Camera3D.KEEP_HEIGHT
              ```
            - **Trauma-based screen shake** (convention; Godot task `screen_shake`). Drive screen shake from a trauma value (0 to 1) that hits add to and that decays over time, with shake strength = trauma² (or trauma³), so small hits barely shake, big ones shake hard, and every shake fades out smoothly.
              Godot 4: Decay trauma by delta each frame and set Camera2D's `offset` from trauma squared times a random or noise value.
              Assumes: `const DECAY := 0.8`; `const MAX_OFFSET := Vector2(32, 24)`; `var trauma := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              trauma = maxf(trauma - DECAY * delta, 0.0)
              offset = MAX_OFFSET * trauma * trauma * Vector2(randf_range(-1.0, 1.0), randf_range(-1.0, 1.0))
              ```
            - **Shake decays per second** (measured; Godot task `screen_shake`). Decay screen shake per second, not per frame (for example trauma -= 0.8 * delta, so a full shake lasts 1.25 s and a light hit about 0.1-0.4 s), otherwise a shake lasts half as long at 120 fps as at 60 fps.
              Godot 4: Subtract DECAY * delta from trauma in `_process(delta)` and clamp it at 0.
            - **Shake the offset, not the position** (measured; Godot task `screen_shake`). Shake the camera's offset (or a child pivot) and set it fresh every frame instead of adding to it, so the follow logic keeps owning the position and the view returns exactly to rest when the shake ends.
              Godot 4: Camera2D: write `offset` every frame; 3D: shake a child node of the camera rig, never the node the follow code moves.
            - **Smooth, rotational shake** (rule-of-thumb). Prefer smooth noise sampled along time (about 10-30 Hz) over a fresh random value every frame, and in 3D prefer a small rotational shake (1-3°) over moving the camera, because per-frame jitter looks like a glitch at high refresh rates and moving a 3D camera can push it into walls.
              Godot 4: Sample a `FastNoiseLite` with `get_noise_1d(time * SHAKE_FREQ)` for each axis and apply it to a child pivot's rotation.
              Assumes: `const SHAKE_FREQ := 20.0`; `var noise := FastNoiseLite.new()`; `var time := 0.0`; `var strength := 0.0`
              ```gdscript
              rotation.z = deg_to_rad(2.0) * strength * noise.get_noise_1d(time * SHAKE_FREQ)
              ```
            - **Never shake the UI** (convention). Keep the HUD and menus still while the world shakes or zooms, so health, ammo and text stay readable exactly when the action gets intense.
              Godot 4: Put the HUD under a `CanvasLayer`; a Camera2D's offset, zoom and shake only move the world canvas.
              ```gdscript
              var hud := CanvasLayer.new()
              hud.layer = 1
              add_child(hud)
              ```
            - **Room to react** (rule-of-thumb). Frame the view so hazards appear at least about 0.5-1 s of travel before the player reaches them at top speed, otherwise reacting turns into memorising the level.
              Godot 4: Choose Camera2D's `zoom` (or the 3D camera distance) so half the visible width is at least MAX_SPEED × the reaction time in the direction of travel.
            - **Pitch clamp and no roll** (measured; Godot task `mouselook_clamp`). Clamp a first-person camera's pitch to about ±89°, and turn yaw and pitch on separate nodes, so the view can never flip over the top or roll the horizon.
              Godot 4: Yaw the body or pivot with `rotate_y` and pitch a child head, clamping its `rotation.x` between `deg_to_rad(-89.0)` and `deg_to_rad(89.0)`.
              Assumes: `const SENS := 0.002`; `var head: Node3D`; `var event := InputEventMouseMotion.new()`
              ```gdscript
              head.rotation.x = clampf(head.rotation.x - event.relative.y * SENS, deg_to_rad(-89.0), deg_to_rad(89.0))
              ```
            - **Third-person pitch range** (rule-of-thumb). Clamp a third-person orbit camera's pitch tighter than first person, around ±70-80°, so it never swings over the character's head or under the floor, where the controls flip and the camera ends up inside the ground.
              Godot 4: Clamp the camera pivot's `rotation.x` between `deg_to_rad(-75.0)` and `deg_to_rad(75.0)` (or narrower looking up from below).

            ## Controls

            Actions, remapping, sticks and input timing.

            - **Named actions** (convention). Gameplay code should read named Input Map actions (move_left, jump), never raw keycodes, so every device and every remapped binding works without changing code.
              Godot 4: Define actions in Project Settings > Input Map and read them with `Input.is_action_just_pressed("jump")`.
              ```gdscript
              var jump_pressed := Input.is_action_just_pressed("jump")
              ```
            - **Remapping** (convention). Let players rebind every action (keyboard, mouse and gamepad) and save the bindings, because fixed layouts lock out left-handed players, other keyboard layouts and players with disabilities.
              Godot 4: Replace an action's events with `InputMap.action_erase_events` and `InputMap.action_add_event`, and save the events in a `ConfigFile` under user://.
              Assumes: `var event: InputEvent = InputEventKey.new()`
              ```gdscript
              InputMap.action_erase_events("jump")
              InputMap.action_add_event("jump", event)
              ```
            - **Physical keys** (convention). Bind WASD-style movement by key position rather than by letter, so the layout lands in the same place on AZERTY, QWERTZ and Dvorak keyboards.
              Godot 4: In the Input Map choose the physical keycode, or in code set `InputEventKey.physical_keycode` instead of `InputEventKey.keycode`.
              ```gdscript
              var ev := InputEventKey.new()
              ev.physical_keycode = KEY_W
              InputMap.action_add_event("move_forward", ev)
              ```
            - **Radial stick deadzone** (convention). Use a radial (circular) deadzone of about 0.1-0.25 on analogue movement sticks and rescale the rest of the range, because per-axis deadzones snap diagonals onto the axes and make slow movement feel notchy.
              Godot 4: `Input.get_vector` applies a circular deadzone and rescales (by default the average of its actions' deadzones; `InputMap.add_action` gives 0.2), while two `Input.get_axis` calls apply it per axis.
              ```gdscript
              var stick := Input.get_vector("move_left", "move_right", "move_up", "move_down", 0.2)
              ```
            - **Stick look vs mouse look** (measured). Multiply analogue-stick look by delta (it is a turn rate, typically 120-300° per second at full tilt) but never multiply mouse motion by delta (it is already a distance), otherwise mouse sensitivity changes with the frame rate.
              Godot 4: Mouse: `rotate_y(-event.relative.x * MOUSE_SENS)` in `_unhandled_input`; stick: `rotate_y(-look.x * STICK_SPEED * delta)` in `_physics_process`.
              Assumes: `const MOUSE_SENS := 0.002`; `const STICK_SPEED := 3.0`; `var event := InputEventMouseMotion.new()`; `var look := Vector2.ZERO`; `var delta := 1.0 / 60.0`
              ```gdscript
              rotate_y(-event.relative.x * MOUSE_SENS)
              rotate_y(-look.x * STICK_SPEED * delta)
              ```
            - **Buffering actions** (convention). Buffer action presses that arrive slightly early (about 0.1-0.2 s before the current move can be cancelled) and perform them as soon as allowed, so attack chains and dodges feel responsive instead of eating inputs.
              Godot 4: Store the press with a time left (counted down by delta) and let the state machine consume it when the next action is allowed.
              Assumes: `const ATTACK_BUFFER := 0.15`; `var attack_buffer := 0.0`
              ```gdscript
              if Input.is_action_just_pressed("attack"): attack_buffer = ATTACK_BUFFER
              ```
            - **Timing windows with grace** (rule-of-thumb). Give combo and timing windows a little grace on both ends (about 2-6 frames, 0.03-0.1 s), because human timing varies by about that much and a one-frame window feels random.
              Godot 4: Count windows in game seconds with delta or a Timer, never in frames, so they stay the same length at any frame rate.
              Assumes: `var combo_window_left := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              combo_window_left = maxf(combo_window_left - delta, 0.0)
              ```
            - **UI first, then gameplay** (convention). Read gameplay input in `_unhandled_input` or by polling actions in `_physics_process`, so a UI control that handles a click or key first stops it from also firing a gameplay action.
              Godot 4: Controls consume events before `_unhandled_input` runs; set a flag there and act on it in the physics step.
              Assumes: `var want_jump := false`
              ```gdscript
              func _unhandled_input(event: InputEvent) -> void:
              	if event.is_action_pressed("jump"):
              		want_jump = true
              ```
            - **Prompts for the device in use** (convention). Show button prompts for the device the player last used (keyboard and mouse, or gamepad) and switch at once, because wrong prompts make players guess.
              Godot 4: In `_input`, set a flag from `event is InputEventJoypadButton` versus `InputEventKey` and mouse events (ignore stick motion inside the deadzone).
              Assumes: `var using_gamepad := false`; `var event: InputEvent = InputEventKey.new()`
              ```gdscript
              using_gamepad = event is InputEventJoypadButton or event is InputEventJoypadMotion
              ```
            - **Mouse capture** (convention). Capture the mouse for mouse look while playing and release it on pause, focus loss or Esc, so players can always get their cursor back.
              Godot 4: Set `Input.mouse_mode` to `Input.MOUSE_MODE_CAPTURED` in play and `Input.MOUSE_MODE_VISIBLE` in menus.
              ```gdscript
              Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
              ```

            ## Feedback and juice

            What the player sees, hears and feels when something happens.

            - **Hit-stop** (convention). Freeze (or nearly freeze) the action for about 2-6 frames (0.03-0.1 s at 60 fps) when a strong hit lands, longer for heavier hits, so impacts feel weighty and the player sees the moment of contact.
              Godot 4: Set `Engine.time_scale` to 0 and wait on `get_tree().create_timer(duration, true, false, true)` (its last argument ignores the time scale) before restoring it.
              ```gdscript
              Engine.time_scale = 0.0
              await get_tree().create_timer(0.06, true, false, true).timeout
              Engine.time_scale = 1.0
              ```
            - **Shake sparingly** (rule-of-thumb). Keep screen shake for big, rare events (explosions, heavy hits, taking damage), short (about 0.1-0.5 s) and small, and never on every step or every shot of a rapid-fire weapon, because constant shake tires the eyes and hides the action.
              Godot 4: Call the camera's add-trauma method from the explosion or hit handler with an amount that matches the event, never from per-frame code.
            - **Squash and stretch** (rule-of-thumb). Stretch the sprite on take-off (about 1.2 tall by 0.8 wide) and squash it on landing (about 1.3 wide by 0.7 tall), easing back over about 0.1-0.2 s and keeping the area roughly constant, so motion reads as weight and spring.
              Godot 4: Tween the visual child's `scale` (never the body or its collision shape), with the sprite's origin at its feet.
              Assumes: `var sprite: Sprite2D`
              ```gdscript
              create_tween().tween_property(sprite, "scale", Vector2.ONE, 0.15).from(Vector2(1.3, 0.7))
              ```
            - **Particles on events** (rule-of-thumb). Burst small, short-lived particles (about 0.2-0.6 s) on take-off, landing, sharp turns and hits, because they make speed and contact visible even when the sprite barely changes.
              Godot 4: Use a `GPUParticles2D` (or `CPUParticles2D` for small counts) with `one_shot` on and call `restart()` at the event.
              Assumes: `var dust: GPUParticles2D`
              ```gdscript
              dust.global_position = global_position
              dust.restart()
              ```
            - **Sound on every action** (convention). Give every player action and impact a sound (jump, land, hit, pick-up, UI click) with a slight random pitch change of about ±5-10%, so repeated sounds don't feel mechanical.
              Godot 4: Use an `AudioStreamRandomizer` stream (`random_pitch` above 1) or set the AudioStreamPlayer's `pitch_scale` with `randf_range` before `play()`.
              Assumes: `var sfx: AudioStreamPlayer`
              ```gdscript
              sfx.pitch_scale = randf_range(0.93, 1.07)
              sfx.play()
              ```
            - **Follow-through, not wind-up** (convention). Put the expressive part of a player action into its follow-through, not before it: startup should be 0-3 frames for jumps and basic attacks, while long anticipation belongs on enemy attacks and deliberately heavy moves, because startup frames are felt as lag.
              Godot 4: In an AnimationPlayer, apply the gameplay effect (velocity, hitbox) on the first frame with a Call Method track and let the remaining keys be follow-through.
            - **Knockback** (rule-of-thumb). Push whatever takes a hit away from the source (a short impulse that settles in about 0.1-0.3 s) and briefly reduce its control, so every hit has a visible direction and force.
              Godot 4: Set the velocity away from the hit position and count a stun timer down by delta before reading input again.
              Assumes: `const KNOCKBACK_SPEED := 400.0`; `var hit_from := Vector2.ZERO`; `var stun_left := 0.0`
              ```gdscript
              velocity = (global_position - hit_from).normalized() * KNOCKBACK_SPEED
              stun_left = 0.2
              ```
            - **Hit flash** (rule-of-thumb). Flash a damaged character white or brightly tinted for about 2-6 frames (0.03-0.1 s) on each hit, so the player knows at once that a hit landed and on whom.
              Godot 4: Use a small canvas shader with a flash uniform set through `ShaderMaterial.set_shader_parameter`; `modulate` multiplies colours, so it can't turn dark pixels white.
              Assumes: `var sprite: Sprite2D`
              ```gdscript
              (sprite.material as ShaderMaterial).set_shader_parameter("flash", 1.0)
              ```
            - **Invulnerability after a hit** (convention). After the player takes damage, give about 0.5-1.5 s of invulnerability with a visible blink, so one mistake doesn't turn into several hits from the same source before the player can react.
              Godot 4: Count an invulnerability timer down by delta, ignore damage while it is above zero and blink the sprite's `visible`.
              Assumes: `var invuln_left := 0.0`; `var sprite: Sprite2D`; `var delta := 1.0 / 60.0`
              ```gdscript
              invuln_left = maxf(invuln_left - delta, 0.0)
              sprite.visible = invuln_left == 0.0 or fmod(invuln_left, 0.1) < 0.05
              ```
            - **Ease-out motion** (convention). Animate UI and anything coming to rest with ease-out curves (fast start, soft stop), usually over 0.1-0.3 s for UI, because linear motion looks mechanical and long transitions make menus feel slow.
              Godot 4: Use a Tween with `set_trans(Tween.TRANS_CUBIC)` and `set_ease(Tween.EASE_OUT)`.
              Assumes: `var panel: Control`
              ```gdscript
              create_tween().tween_property(panel, "position:y", 0.0, 0.2).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
              ```
            - **Feedback in proportion** (rule-of-thumb). Scale feedback to importance (a pick-up gets a small pop and sound; a boss kill gets hit-stop, shake, particles and a music sting), because if everything is loud nothing stands out and the screen becomes unreadable.
              Godot 4: Route events through one feedback function that takes a weight and scales trauma, hit-stop length and particle amount from it.
            - **Shooting kick** (rule-of-thumb). Combine a small camera kick (about 0.5-2° up), a muzzle flash of 1-2 frames, a punchy sound and a recoil that recovers in 0.1-0.3 s, so firing feels powerful even before the shot lands.
              Godot 4: Add the kick to a pivot's `rotation.x` and ease it back to 0 with an exp-based weight.
              Assumes: `const RECOVER := 12.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              rotation.x = lerpf(rotation.x, 0.0, 1.0 - exp(-RECOVER * delta))
              ```
            - **Rumble** (convention). Use short gamepad rumble pulses (about 0.1-0.3 s; the weak motor for small events, the strong one for heavy impacts) and let players turn rumble off, because constant vibration numbs and annoys.
              Godot 4: Call `Input.start_joy_vibration(device, weak, strong, duration)`.
              ```gdscript
              Input.start_joy_vibration(0, 0.2, 0.6, 0.15)
              ```
            - **Landing feedback** (rule-of-thumb). Mark every landing on the frame it happens with a sound, a small dust puff and a 0.1-0.2 s squash, scaled by the fall speed, because landings are where players judge whether a jump went right.
              Godot 4: Detect the landing frame by comparing `is_on_floor()` with last frame's value, and use last frame's velocity.y as the impact speed.
              Assumes: `var was_on_floor := false`
              ```gdscript
              var landed := is_on_floor() and not was_on_floor
              was_on_floor = is_on_floor()
              ```
            - **Slow motion** (rule-of-thumb). Use slow motion (a time scale around 0.2-0.5 for 0.3-1 s) only for rare climactic moments, and ease time back to normal, because frequent slow motion loses its impact and slows the game down.
              Godot 4: Set `Engine.time_scale` and tween it back with a Tween that ignores the time scale (`Tween.set_ignore_time_scale`).
              ```gdscript
              Engine.time_scale = 0.3
              create_tween().set_ignore_time_scale(true).tween_property(Engine, "time_scale", 1.0, 0.5)
              ```

            ## Readability

            Whether the player can tell, at a glance, what matters.

            - **Telegraphing attacks** (convention). Telegraph every enemy attack with a distinct wind-up (pose, flash, sound) that lasts well beyond reaction time, roughly 0.3-1 s (shorter on hard difficulty, longer for big attacks), so dodging is a skill rather than luck.
              Godot 4: Give the enemy a wind-up state with a one-shot Timer that plays the telegraph and only enables the hitbox on `Timer.timeout`.
              Assumes: `var windup: Timer`
              ```gdscript
              windup.wait_time = 0.5
              windup.one_shot = true
              windup.start()
              ```
            - **Distinct silhouettes** (convention). Give the player, each enemy type and each interactive object a silhouette that is recognisable as a solid black shape at gameplay size, because players identify things by outline first, at a glance and in motion.
              Godot 4: Check it by temporarily setting `modulate = Color.BLACK` on the sprites, or by looking at a screenshot as flat shapes.
              ```gdscript
              modulate = Color.BLACK
              ```
            - **Value contrast** (convention). Gameplay-relevant things (player, enemies, hazards, pick-ups, platforms) need clear brightness contrast with a background that is lower in contrast and saturation, so the playable layer stands out even in greyscale or for colour-blind players.
              Godot 4: Check the screen in greyscale (a full-screen ColorRect with a luminance shader on a top CanvasLayer) and dim background layers with `modulate`.
              ```gdscript
              modulate = Color(0.7, 0.7, 0.8)
              ```
            - **Consistent visual language** (convention). Keep one visual language: a colour, shape or effect always means the same thing (for example everything that hurts is red-orange and spiky, everything breakable shows the same cracks), so players learn the rules once and can trust them.
              Godot 4: Keep the shared look in one place (a Theme, shared materials or a constant such as HAZARD_COLOR) instead of per-node colours.
              ```gdscript
              const HAZARD_COLOR := Color(1.0, 0.35, 0.1)
              ```
            - **Forgiving hitboxes** (rule-of-thumb). Make the player's hurtbox smaller than its sprite (often 60-80% of it) and pick-ups' hitboxes larger, so near-misses go the player's way, which feels fair rather than cheap.
              Godot 4: Use a separate Area2D hurtbox with its own smaller CollisionShape2D, apart from the body's collision shape used for walls.
            - **Readable projectiles** (rule-of-thumb). Make enemy projectiles contrast with everything else (bright, often with a dark outline), slow enough to be seen for at least about 0.3-0.5 s before they arrive, and different from the player's own shots, because players can only dodge what they can read.
              Godot 4: Give enemy bullets their own material or `modulate`, their own collision layer, and a speed no higher than the spawn distance divided by the reaction time.
            - **State hysteresis** (measured; Godot task `state_machine_enemy`). Give AI decisions hysteresis (for example enter attack range under 1.5 m but leave it only beyond 2.0 m), so an enemy near a threshold doesn't flicker between states, which reads as a glitch and makes it unpredictable.
              Godot 4: Use separate enter and exit distances in each state of an `enum State` machine.
              Assumes: `enum State { IDLE, CHASE, ATTACK, RETURN }`; `var state: State = State.IDLE`; `var dist := 0.0`
              ```gdscript
              if state == State.CHASE and dist < 1.5: state = State.ATTACK
              elif state == State.ATTACK and dist > 2.0: state = State.CHASE
              ```
            - **Off-screen indicators** (convention). Point to important things that are off-screen (enemies about to attack, objectives) with markers at the screen edge, because players can't react to threats they can't see.
              Godot 4: Project the target with `Camera3D.unproject_position` (check `Camera3D.is_position_behind` first) and clamp the marker to the visible rect.
              Assumes: `var target_pos := Vector3.ZERO`
              ```gdscript
              var cam := get_viewport().get_camera_3d()
              var screen_pos := cam.unproject_position(target_pos)
              ```
            - **HUD that fits every screen** (convention). Anchor HUD elements to screen corners and edges and test at 16:9, 16:10 and 21:9, so nothing important is cropped or stranded on other displays.
              Godot 4: Use Control anchor presets inside a CanvasLayer, and set `display/window/stretch/mode` to canvas_items and `display/window/stretch/aspect` to expand.
              ```gdscript
              set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
              ```
            - **Clear cause of damage** (convention). When the player takes damage or dies, make the cause obvious (what hit them and from where), because players accept deaths they understand and quit over ones they don't.
              Godot 4: Pass the source along with the damage, for example `signal damaged(amount: int, source: Node)`, so effects and the death screen can point at it.
              ```gdscript
              signal damaged(amount: int, source: Node)
              ```

            ## Physics setup

            Slopes, layers and masks, one-way platforms, fast objects.

            - **Walkable slope angle** (measured; Godot task `slope_3d`). Choose the steepest walkable slope on purpose (45° is Godot's default; 30-50° is typical) and remember that floor_max_angle is in radians, because 45 there means 45 radians and makes every wall a floor.
              Godot 4: Set `floor_max_angle = deg_to_rad(45.0)` on the CharacterBody.
              ```gdscript
              floor_max_angle = deg_to_rad(45.0)
              ```
            - **Standing still on slopes** (measured; Godot task `slope_3d`). A character standing still on a walkable slope should not slide down it, so keep floor_stop_on_slope on (Godot 4's default) instead of carrying over the Godot 3 habit of turning stop_on_slope off.
              Godot 4: Leave `floor_stop_on_slope = true` on the CharacterBody.
              ```gdscript
              floor_stop_on_slope = true
              ```
            - **Floor snap** (measured; Godot task `slope_3d`). Snap to the floor when walking down slopes and over bumps (a snap length of about 0.1-0.5 m in 3D), so the character stays grounded instead of launching off and bouncing, which also keeps `is_on_floor()` steady for jumping.
              Godot 4: Set `floor_snap_length`; Godot skips the snap while the body moves up, so jumps still leave the ground.
              ```gdscript
              floor_snap_length = 0.3
              ```
            - **Same speed up and down slopes** (rule-of-thumb). Keep horizontal speed the same uphill and downhill when slopes shouldn't change pace, because players read a slowdown on a gentle ramp as sticky controls.
              Godot 4: Set `floor_constant_speed = true` on the CharacterBody.
              ```gdscript
              floor_constant_speed = true
              ```
            - **Collision layer vs mask** (measured; Godot task `collision_layers`). A collision layer is what an object is and its mask is what it collides with or detects, and the Inspector numbers layers from 1 while the property stores bits, so layer 3 is the value 4 (1 << 2).
              Godot 4: Use `set_collision_layer_value(3, true)` and `set_collision_mask_value(1, true)` with Inspector numbers, or bits like `collision_layer = 1 << 2`.
              ```gdscript
              collision_layer = 0
              set_collision_layer_value(3, true)
              set_collision_mask_value(1, true)
              ```
            - **A layer plan** (convention). Plan named layers up front (world, player, enemies, pick-ups, projectiles…) and name them in Project Settings, because ad-hoc bits turn into 'why does this pass through that' bugs.
              Godot 4: Name them under `layer_names/2d_physics/layer_1` and so on in Project Settings > Layer Names, and set masks per object type in one place.
              ```gdscript
              var layer_name: String = ProjectSettings.get_setting("layer_names/2d_physics/layer_1")
              ```
            - **One-way platforms and drop-through** (convention; Godot task `one_way_platform_2d`). One-way platforms should block only from above, and dropping through one should switch off the player's mask for that layer for a moment (about 0.1-0.3 s) and switch it back on, never the platform's own layer, so the platform is solid again for everyone afterwards.
              Godot 4: Turn on `CollisionShape2D.one_way_collision` for the platform's shape; drop with `set_collision_mask_value(2, false)` and turn it back on after a short Timer.
              ```gdscript
              set_collision_mask_value(2, false)
              await get_tree().create_timer(0.2).timeout
              set_collision_mask_value(2, true)
              ```
            - **Fast objects tunnel** (measured). Anything that moves more than about half its own size per physics step needs a ray or shape cast or continuous collision detection, otherwise it can pass straight through walls and targets.
              Godot 4: Use a `RayCast2D` or `PhysicsDirectSpaceState2D.intersect_ray` for hitscan shots, or `continuous_cd` on a fast RigidBody2D.
              ```gdscript
              continuous_cd = RigidBody2D.CCD_MODE_CAST_SHAPE
              ```
            - **Character body for the player** (convention). Use a CharacterBody for a player you want tight control over and a RigidBody for things that should tumble and react, because a rigid-body player inherits bounce, friction and inertia that fight precise controls.
              Godot 4: Player: `CharacterBody2D`/`CharacterBody3D` with `move_and_slide()`; crates and debris: `RigidBody2D`/`RigidBody3D` moved with `RigidBody2D.apply_central_impulse`.
              ```gdscript
              apply_central_impulse(Vector2(0, -300))
              ```
            - **Pushing crates** (convention). A CharacterBody doesn't push rigid bodies by itself, so apply a small impulse to each rigid body it slides into, otherwise crates act like walls.
              Godot 4: Loop over `get_slide_collision_count()` after `move_and_slide()` and push each RigidBody2D away from the contact normal.
              Assumes: `const PUSH := 20.0`
              ```gdscript
              for i in get_slide_collision_count():
              	var c := get_slide_collision(i)
              	if c.get_collider() is RigidBody2D: (c.get_collider() as RigidBody2D).apply_central_impulse(-c.get_normal() * PUSH)
              ```

            ## Performance feel

            Frame pacing, frame-rate independence and smooth rendering.

            - **Steady frame time** (convention). A steady frame time matters more than a high average: an even 60 fps feels smoother than 90 fps with spikes, because players notice a single long frame (say 50 ms) even when the average looks fine.
              Godot 4: Watch frame time, not only FPS: the debugger's Monitors tab, or `Performance.get_monitor(Performance.TIME_PROCESS)` in a debug overlay.
              ```gdscript
              var frame_ms := Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
              ```
            - **Physics interpolation** (convention). Turn on physics interpolation when physics runs at a fixed 60 Hz but screens refresh at 120-240 Hz, so bodies render smoothly between physics steps instead of stuttering, and reset it after a teleport.
              Godot 4: Enable `physics/common/physics_interpolation` in Project Settings and call `reset_physics_interpolation()` on a node after moving it instantly.
              ```gdscript
              reset_physics_interpolation()
              ```
            - **Scale changes by delta** (measured; Godot task `framerate_independent_2d`). Scale every per-second change by delta (speed changes, timers, decays) and never apply a fixed amount or a fixed lerp weight per frame, so the game plays the same at 30, 60 or 144 Hz.
              Godot 4: Write `velocity = velocity.move_toward(target_velocity, ACCELERATION * delta)` in `_physics_process(delta)`.
              Assumes: `const ACCELERATION := 1200.0`; `var target_velocity := Vector2.ZERO`; `var delta := 1.0 / 60.0`
              ```gdscript
              velocity = velocity.move_toward(target_velocity, ACCELERATION * delta)
              ```
            - **Timers in game time** (measured; Godot task `cooldown_timer`). Count cooldowns and windows in game seconds (delta or a Timer node), never in frames or wall-clock time, so they last the same at 30, 60 or 144 ticks per second, slow down with the time scale and stop while paused.
              Godot 4: Use a one-shot Timer started on use, or count down with `maxf(cooldown_left - delta, 0.0)`; Timers stop while the tree is paused unless their `process_mode` says otherwise.
              Assumes: `var cooldown_left := 0.0`; `var delta := 1.0 / 60.0`
              ```gdscript
              cooldown_left = maxf(cooldown_left - delta, 0.0)
              var ready_to_fire := cooldown_left == 0.0
              ```
            - **Camera in step with its target** (convention). Move the camera in the same loop as what it follows (both in the physics step), or rely on physics interpolation, because a camera updated at 144 Hz chasing a body moved at 60 Hz makes the body jitter.
              Godot 4: For a Camera2D following a physics body without interpolation, set `process_callback` to `Camera2D.CAMERA2D_PROCESS_PHYSICS`; a scripted camera follows in `_physics_process`.
              ```gdscript
              process_callback = Camera2D.CAMERA2D_PROCESS_PHYSICS
              ```
            - **Physics tick rate** (measured). For fast action games, consider a 120 Hz physics rate, because it halves the worst-case delay from input to movement (about 8 ms per step instead of 17 ms) and reduces tunnelling, at the cost of CPU time.
              Godot 4: Set `Engine.physics_ticks_per_second = 120` (or the Physics Ticks per Second project setting); code scaled by delta keeps working.
              ```gdscript
              Engine.physics_ticks_per_second = 120
              ```
            - **VSync and latency** (convention). VSync removes tearing but can add one or two frames of input latency (17-33 ms at 60 Hz), so keep it on by default and offer an option and a frame-rate cap for players who prefer responsiveness.
              Godot 4: Use `DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ADAPTIVE)` (or the vsync_mode project setting) and `Engine.max_fps`.
              ```gdscript
              DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ADAPTIVE)
              Engine.max_fps = 144
              ```
            - **No hitch on first use** (rule-of-thumb). Load scenes and effects that spawn mid-action (bullets, hit effects) ahead of time and show new effects once during loading, so the first explosion doesn't stall the game (a 50 ms hitch is easy to feel).
              Godot 4: Use `preload` for scenes spawned often, keep frequently spawned nodes in a pool instead of `queue_free()`, and play each particle effect once behind the loading screen.

            ## Level and difficulty

            Teaching, pacing, checkpoints and retries.

            - **Teach, test, twist** (convention). Introduce each mechanic in a safe space (teach), then ask the player to use it under light pressure (test), then combine it with something else or change the context (twist), so players learn by doing without text tutorials.
              Godot 4: Build levels from small scenes (one PackedScene per challenge) so teach, test and twist rooms can be reordered and playtested on their own.
            - **Safe first encounter** (convention). The first time a hazard appears, let the player see it before it can hurt them (or make the first hit cheap), so the lesson is 'that is dangerous' and not 'I died for no reason'.
              Godot 4: Place the first instance where the camera reveals it from a safe spot.
            - **Sawtooth difficulty** (convention). Raise difficulty in a sawtooth (tension builds, then a rest or reward, then a slightly higher peak) rather than a straight line, because constant escalation exhausts players and flat stretches bore them.
              Godot 4: Drive it from data: an exported Curve sampled by progress with `Curve.sample` (Godot 3's `interpolate` is gone).
              ```gdscript
              @export var difficulty: Curve
              var level_difficulty := difficulty.sample(0.5)
              ```
            - **Checkpoint spacing** (rule-of-thumb). Space checkpoints so a death costs at most about 1-3 minutes of replay (less in hard sections), because repeating long easy stretches to retry one hard part is punishment, not challenge.
              Godot 4: Store the checkpoint position when the player passes it and respawn there; save it under user:// if it must survive quitting.
            - **Fast retry** (rule-of-thumb). Get the player from death back to control fast, under about 1 s in precision platformers and a few seconds elsewhere, with nothing unskippable, because waiting turns failure into frustration.
              Godot 4: Reset the player in place, or call `get_tree().reload_current_scene()` right after a short death effect.
              ```gdscript
              get_tree().reload_current_scene()
              ```
            - **Playtest with fresh eyes** (convention). Playtest with people who haven't seen the game, watch without explaining and note where they hesitate, die or get lost (3-5 fresh players reveal most problems), because the developer can no longer see what is unclear.
              Godot 4: Log deaths and positions to a file under user:// for heatmaps, and show `Engine.get_frames_per_second()` in a debug overlay while testing.
              ```gdscript
              var fps := Engine.get_frames_per_second()
              ```
            - **Guide with the level** (convention). Guide players with level geometry, light and colour (light leads the eye, open spaces read as safe, narrow ones as tense) rather than arrows and text, so the way forward feels discovered rather than dictated.
              Godot 4: Light the path with PointLight2D or OmniLight3D and contrasting colours, and push unimportant areas back with the WorldEnvironment's fog.

            ## Accessibility

            Options that let more people play.

            - **Subtitles and captions** (convention). Offer subtitles for all speech and captions for important sounds, with speaker names, a background box for contrast and a size option, because many players play muted or are hard of hearing.
              Godot 4: Use a Label with `autowrap_mode` set to `TextServer.AUTOWRAP_WORD_SMART` in a PanelContainer on a top CanvasLayer, sized from a setting.
              ```gdscript
              autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
              ```
            - **Never colour alone** (convention). Never use colour as the only cue (add a shape, icon, pattern or text) and avoid red/green-only distinctions, because about 1 in 12 men and 1 in 200 women have some colour-vision deficiency.
              Godot 4: Give team or state markers distinct icons or outlines as well as `modulate` colours, and test with a desaturating shader.
            - **Hold or toggle** (convention). Offer toggle as an alternative to hold for sustained actions (sprint, aim, crouch, block), because holding a button for long periods is painful or impossible for some players.
              Godot 4: Flip a flag on each press when the toggle setting is on, otherwise follow `Input.is_action_pressed`.
              Assumes: `var toggle_sprint := false`; `var sprinting := false`; `var event: InputEvent = InputEventKey.new()`
              ```gdscript
              if toggle_sprint and event.is_action_pressed("sprint"): sprinting = not sprinting
              elif not toggle_sprint: sprinting = Input.is_action_pressed("sprint")
              ```
            - **Reduce camera motion** (convention). Provide a screen-shake strength slider (0-100%) and options to reduce camera motion (head bob, sway, motion blur), because these cause motion sickness and headaches for some players.
              Godot 4: Multiply added trauma by the saved setting before applying it.
              Assumes: `var trauma := 0.0`; `var amount := 0.5`; `var shake_setting := 1.0`
              ```gdscript
              trauma = minf(trauma + amount * shake_setting, 1.0)
              ```
            - **Limit flashing** (convention). Avoid full-screen flashes faster than 3 per second and large saturated red flashes, and offer a reduce-flashing option, because rapid flashing can trigger seizures in photosensitive players.
              Godot 4: Put a cooldown of at least 0.34 s between flash effects and lower their strength when the setting is on.
            - **Scalable text** (convention). Let players scale UI text and the HUD (for example 80-200%) and keep the default text readable from a couch on a TV, because small text is among the most common accessibility complaints.
              Godot 4: Change `Window.content_scale_factor` (via `get_window()`) for the whole UI, or `Theme.default_font_size` for text.
              ```gdscript
              get_window().content_scale_factor = 1.5
              ```
            - **Assist options** (convention). Offer assist options (a slower game speed such as 50-90%, extra health, invincibility, skipping a section), described neutrally, so players who can't meet the default challenge can still finish the game.
              Godot 4: For game speed set `Engine.time_scale` from the setting; everything already scaled by delta slows evenly.
              ```gdscript
              Engine.time_scale = 0.8
              ```
            - **Settings that stick** (convention). Save control and accessibility settings the moment they change and apply them before the first screen, so players who need them never have to play without them.
              Godot 4: Write them with a `ConfigFile` to user://settings.cfg and load it in an autoload's `_ready()`.
              ```gdscript
              var cfg := ConfigFile.new()
              cfg.set_value("access", "shake", 0.5)
              cfg.save("user://settings.cfg")
              ```
            - **Pause any time** (convention). Let players pause at any moment, cutscenes included, and make sure timers, cooldowns and animations stop too, because real life interrupts and some players need breaks.
              Godot 4: Set `get_tree().paused = true` and give the pause menu `process_mode = Node.PROCESS_MODE_WHEN_PAUSED`.
              ```gdscript
              get_tree().paused = true
              process_mode = Node.PROCESS_MODE_WHEN_PAUSED
              ```
            """#
        ]
    )

    // MARK: - model-workshop

    static let modelWorkshop = BuiltinSkill(
        slug: "model-workshop",
        skillMarkdown: #"""
            ---
            name: model-workshop
            description: >-
              Make the user's own private version of a local model (Qwen, GLM, Gemma) that
              knows what they want: Godot 4, their books, their answers. Use when they ask
              to teach, train or fine-tune it (LoRA on their Spark or rented GPUs), add
              knowledge, rebuild it, or feed it books, PDFs or docs. Uses Periscope.
            argument-hint: "[path to a .gguf model file] [what it should learn]"
            ---

            # What this is

            The user keeps what a model should know in **knowledge packs**: plain files
            in `~/KnowledgePacks`, the permanent copy that outlives any model. From a pack
            and a model file, Periscope builds a **variant**, the user's own version of
            that model, and records a recipe so the variant can be rebuilt when a newer
            base model comes out. Vision also puts the packs' confirmed facts into every
            chat (retrieval), which works with ANY model, including ones that can't be
            trained here.

            Be a patient guide. The user is a Python programmer, not an ML researcher. Use
            plain words. Show the exact command or call for each step, so they can repeat
            it without you. Never claim a model "learned" something unless a scorecard
            verdict says so.

            # The flow (do the steps in order and skip what's already done)

            1. **Periscope running?** Call `periscope` GET `/status`. If the tool is missing
               or Periscope doesn't answer, ask the user to open the Periscope app (its engine
               writes `~/.periscope/engine.json`). Every step also has a CLI form
               (`python -m periscope.packs ...`, see `reference.md`) that runs without the app.
            2. **The model file.** Get the path to their `.gguf` (ask, or `GET /models`).
               Call POST `/variants/inspect {model_path}` and tell them in one or two
               sentences what it is and which path applies. Go by what this Periscope answers
               (`supported.how` and `methods`), never by a list you remember: what it can open
               depends on its version, and newer ones open far more.
               - **compile**: it trains the packs into a copy of the weights and exports a new
                 GGUF.
               - **local-lora**: the model is large, so Periscope reads it piece by piece from
                 its file and trains a small **adapter** next to it, on this Mac. Nothing is
                 sent anywhere and the model file stays as it is; llama.cpp loads both. The
                 plan (step 8) says how long it takes on this machine and whether it is worth
                 it: read that out before building. Models larger than the memory work too,
                 only slower.
               - **retrieval only**: this Periscope can't train the model here, so Vision
                 serves the pack in every chat and Periscope measures how much that helps.
                 Say WHY, from the `reason` field. If it says the family isn't supported, a
                 newer Periscope may well open it: suggest updating first. For Qwen4 and
                 GLM-5.3-Flash there is also the **private LoRA path** below, on other
                 machines, but only once the benchmark (step 6) shows retrieval isn't enough.
            3. **What it should know.** `knowledge_search` with an empty query lists the packs.
               Create or choose one. Sources, any mix:
               - Their own answers from chats: `knowledge_add`, or "Teach This Answer to My
                 Models" on a reply. Use `confirmed: true` only when the user explicitly
                 approved the item.
               - Godot's official docs: POST `/packs/seed/godot-docs {version: "4.8-stable"}`
                 (a job). It creates "Godot 4.8 (official docs)" with confirmed facts and
                 ready-made test questions. Then POST `/packs/seed/godot-manual {version:
                 "4.8-stable"}` (a job) adds the manual's best-practice pages to that pack
                 (`pages: [...]` picks pages).
               - Godot's official demo projects: POST `/packs/seed/godot-demos {version:
                 "4.8-stable", demos: "curated"}` (a job; `"all"` or a list of names) imports
                 working code into "Godot 4.8 (official demos)" (`pack` names another).
               - Game feel: POST `/packs/seed/game-feel {confirm: false, with_references: true}`
                 (a job) creates "Game feel & 3Cs" (coyote time, jump buffer, camera
                 smoothing and shake, frame-rate independence). Pass `confirm: true` only
                 after the user has read the facts and approved them.
               - Books they own: POST `/packs/{pack}/import/book {paths: [...]}` (a job).
                 EPUB, PDF, or photos/scans (JPG/PNG) of print pages. See **Books** below.
               - PDFs: POST `/packs/{pack}/import/pdf {paths: [...]}`.
            4. **Review.** Imported facts arrive as *proposed*. Show the user a sample
               (`GET /packs/{pack}/facts?status=proposed`), and confirm the ones they
               approve: POST `/packs/{pack}/facts/confirm {ids}`. Only confirmed facts are
               served in chats and trained.
            5. **Godot as the judge** (for Godot packs). `GET /godot` (POST `/godot/install` if
               it's missing). Then:
               - POST `/packs/{pack}/godot/verify`: Godot parse-checks every code sample in
                 the pack and marks broken (often Godot 3) code.
               - POST `/packs/{pack}/godot/loop {task, n}`: generates candidate scripts for a
                 movement or camera task, Godot runs each one headless, and the passing ones
                 become confirmed behaviours (failing ones become "don't do this" pairs).
                 `GET /godot/tasks` lists the tasks (camera-relative WASD, 2D top-down,
                 platformer, mouse-look clamp, facing, and the game-feel and frame-rate tasks).
               - POST `/packs/{pack}/godot/references {tasks}` (a job): the suite's own
                 reference answers, which pass Godot's checks, become confirmed behaviours.
               - Check one script: POST `/godot/check {code, strict: "typed"}` adds Godot's
                 warnings for untyped code (`"all"`: every warning). POST `/godot/lint {code}`
                 returns findings (`line, rule, severity, message, hint`) for Godot 3 code,
                 missing delta, constant lerp weights and other habits.
            6. **The Godot benchmark: how good is the model at Godot, and does context
               fix it?** POST
               `/godot/bench {target_url, model, conditions: ["closed", "rules", "retrieval",
               "rules+retrieval"], packs, n: 3}` (a job; `tasks` and `thinking` optional).
               Each task is judged by Godot itself. *closed* is the model alone, *rules* adds
               the skill's rules to the prompt, *retrieval* adds the packs' facts. Report the
               pass rate per condition (`GET /godot/bench/{id}`; `GET /godot/bench` lists
               earlier runs). If rules or retrieval fix the failures, that's the answer: Vision
               already serves them in every chat, with any model, and nothing needs training.
            7. **Tests.** A pack needs held-out test questions before anything is trained
               or scored: POST `/packs/{pack}/tests` (needs a teacher model), or use the
               probes the docs pack ships with.
            8. **Plan.** POST `/variants/plan {model_path, packs: [...]}`. Show the `summary`,
               the steps with their commands, and anything `missing`. If the user wants it
               friendlier, POST `/variants/explain {plan}` (AI help through the teacher model).
            9. **Build.** POST `/variants/build {name, model_path, packs, register}` with
               `wait` (it trains, then scores base vs compiled, and promotes only if the
               verdict says it helped). A **local-lora** build can take hours: start it, tell
               the user the estimate, and look at the job now and then instead of waiting on
               it. For retrieval-only models it records the recipe and trains nothing. That's
               expected, so say so.
            10. **Report honestly.** Give the verdict and its reasons, the scorecard numbers
               (closed-book / with retrieval / compiled / compiled + retrieval), and the
               output paths (GGUF, Ollama name, Modelfile; for an adapter its file and the
               `llama-server` command from the report, thinking off, because that is how it was
               trained and tested). If the verdict says "don't
               keep", say the pack still works through retrieval, and suggest more or better
               behaviours or more steps.
            11. **A newer base model came out:** POST `/variants/{slug}/rebuild {model_path}`.
                The same packs are re-applied at their current versions, and both bases are
                recorded. Nothing trained for one checkpoint carries over to another, which
                is why the packs are the permanent copy.

            # Private LoRA: Qwen4 and GLM-5.3-Flash (only after the benchmark)

            Only when `/variants/inspect` says the model can't be trained here, the plan says
            the Mac would take too long, or the user wants the Mac free: this path trains a
            LoRA adapter on other machines and brings it home. What ran, on tiny models on CPU:
            the training export, `train_lora.py`, the GGUF conversion, `lora fuse`,
            `lora merge` and `/lora/eval`. Unsloth (route `gguf`) ran only against a
            stand-in, the EXL3 conversion and `variant.sh` on a Spark haven't run anywhere,
            the cloud providers only against stand-ins, and
            **nothing has run on Qwen4, GLM-5.3-Flash, a DGX Spark or a real cloud service**.
            Say so, and call each step "to check on your Spark".

            0. **Benchmark first.** Score the pack (`/packs/{pack}/score`) and run the Godot
               benchmark (step 6) on the model they serve today. Train only when closed-book
               is clearly short, retrieval and the rules don't close the gap (or they need it
               without that context), and the packs have confirmed behaviours plus held-out
               tests. A LoRA learns behaviours (habits, style, Godot 4 not 3) best; single
               facts are retrieval's job.
            1. **Recipe.** POST `/lora/recipe {model: "qwen4" or "glm", packs, base_gguf,
               base_hf}` (a job; `model: "auto"` reads the GGUF header). It writes one folder
               (`<packs root>/_lora/<slug>/`, or `out`): `data/` (the training export),
               `train_lora.py`, `convert_and_serve.sh`, `recipe.env`, `README.md`,
               `recipe.json`. `GET /lora/recipes` lists them. Nothing is uploaded; packs from
               books they own make a recipe marked private, for their own training only.

            **Qwen4 35B-A3B, on their Spark** (nothing leaves their machines):

            2. Copy the folder to the Spark, stop the served model (training needs its
               memory), install `requirements-spark.txt` in a venv and run the README's train
               command. Route `gguf` (what the recipe picks when it has their GGUF): Unsloth
               trains on the quantized GGUF they serve, the route that fits one Spark; here
               it has only run against a stand-in Unsloth. Route `lora16` (a 16-bit
               attention-only LoRA with transformers + PEFT) does NOT fit a Spark: Qwen4 is
               ~56B parameters with its PLE table, so it needs about 130-134 GB. It is the
               fallback for a rented H200 141GB or 2x H100 80GB (cloud training below, which
               uploads their data), or about 84 GB on a box that keeps the PLE table off the
               GPU (`ple_offload`; `train_lora.py` doesn't do that by itself).
            3. `./convert_and_serve.sh qwen4` (`DRY_RUN=1` prints it first): llama.cpp's
               `convert_lora_to_gguf.py`, then `lora fuse adapter.gguf --base SERVED.gguf
               --out adapter-fused.gguf` (llama.cpp refuses Qwen4's split
               `in_proj_qkv`/`in_proj_z` adapters until they're fused into the GGUF's
               `attn_qkv_gate`), then `llama-server -m SERVED.gguf --lora adapter-fused.gguf`.
               Never train routed experts: llama.cpp can't load expert LoRAs (the merge
               route is the way out).
            4. **Verdict**: POST `/lora/eval {url, model, toggle_lora: true, packs, recipe}`
               (a job) switches the adapter off, then on, in the same llama-server and
               scores both on the held-out tests and the Godot tasks. A server started with
               `--api-key` needs `api_key_env`: the name of the variable holding the key,
               never the key itself.

            **GLM-5.3-Flash, trained on rented GPUs, served on one Spark** (320B: a 16-bit
            LoRA needs about 768 GB of GPU memory, one 8x H200 or 8x B200 machine):

            2. Train it with **cloud training** below (`ssh` to a rented box, or `hf-jobs`).
               Not Together or Fireworks: they offer GLM-5.3, not GLM-5.3-Flash, and an
               adapter trained on one doesn't fit the other.
            3. Home again: `lora merge --base-hf GLM_DIR --adapter ADAPTER --out MERGED
               --dtype bf16` (shard by shard, low memory), then `lora exl3-command --merged
               MERGED --out EXL3` (prints the exllamav3 command, 2.5 bpw; it needs a CUDA GPU),
               then in their `glm-5.3-flash-1210-dgx-spark` checkout: `./scripts/variant.sh
               check EXL3`, `./scripts/variant.sh use EXL3 NAME`, `./start.sh restart` (it
               answers as `GLM-5.3-Flash-NAME`; `./scripts/variant.sh stock` goes back).
            4. **Verdict**: one Spark holds one GLM, so score the stock model first and save
               it: `/lora/eval {url, model: "GLM-5.3-Flash", kind: "tensorfold",
               save_base_report: true, packs, recipe}`; after switching, `/lora/eval
               {url, model: "GLM-5.3-Flash-NAME", kind: "tensorfold",
               against_report: "latest", recipe}`. Against the stock EXL3 the difference
               is the adapter plus a different quantization: say so.

            Report the verdict as Periscope gives it: keep the adapter only if `verdict.keep`
            is true, with its reasons. If not, take it out (no `--lora`, or `variant.sh
            stock`): the packs still work through retrieval.

            # Cloud training: rented GPUs (it uploads their data, so they decide)

            Providers: `hf-jobs` (Hugging Face Jobs), `together` (Together AI), `fireworks`
            (Fireworks AI; the variant may stay hosted there), `ssh` (any GPU machine they
            can SSH into: a rented box, a second Spark). Built from the services' docs and
            tested against stand-ins, **not yet run against the real services**: say so.

            1. GET `/lora/cloud/providers` shows which are set up. **Never ask for an API key
               in chat and never send one**: the user adds it in Periscope themselves (the
               Workshop's Private LoRA panel, Train in the cloud, Add key…; or
               `python -m periscope.packs lora cloud login PROVIDER`). The tool refuses
               `/lora/cloud/login`.
            2. POST `/lora/cloud/plan {recipe, provider, options}` uploads nothing. Show the
               user `consent.text` word for word, the notes and warnings, the cost estimate,
               and say plainly when `consent.private_data` is true (text from books they own).
            3. Only after they say yes in this chat: POST `/lora/cloud/submit {recipe,
               provider, options, consent}` with the SAME options and the plan's `consent`
               block, `uploads_ok: true`. Book text needs a second, separate yes:
               `private_data_ok: true` only when they agreed to send their books' text to
               that provider. Outside full access, Vision asks them again before sending
               (twice for book text), quoting Periscope's own plan, which it fetches itself;
               it refuses a consent block whose text or binding isn't the plan's. Under full
               access nobody is asked, so their yes in this chat is the only one: never
               submit without it. If they decline, stop: no retry, no other way to upload.
               A changed plan is refused ("Nothing was sent"): plan again.
            4. GET `/lora/cloud/jobs/{id}` for the state (`?logs=200` adds the log's end;
               `id` is the submit's `id`). POST `/lora/cloud/jobs/{id}/fetch`
               (a job) brings the adapter into `<recipe>/cloud/results/` and returns
               `next_steps`: give them those commands as they are (they lead to step 3 and 4
               above).
            5. Once the adapter is home, suggest POST `/lora/cloud/jobs/{id}/forget` (it
               deletes the uploaded data there); `.../cancel` stops a running job.
               `delete_adapter` (hf-jobs), `forget_model` or `forget_job` (fireworks) also
               delete what the paid run made, so only after fetch (Vision asks first). An
               hf-jobs job forgotten without `delete_adapter` follows what it was submitted
               with: send `delete_adapter: false` to keep the adapter's repository.

            # Books: the rules (enforce them, don't just mention them)

            - Only books the user owns, for their own private use. Packs built from them are
              marked `personal-copy`, and Periscope refuses to export or share them without
              an explicit force flag. Never offer to share, upload or publish them.
            - **No DRM removal, ever.** If Periscope reports a DRM-protected EPUB, tell the user
              to use a DRM-free copy, or to photograph or scan pages of their print copy. Don't
              suggest tools or tricks to strip DRM.
            - Book pages are read by a **local** reader model by default. Pass
              `allow_hosted: true` only if the user explicitly agreed to send that book's
              pages to the named hosted service in this conversation.
            - The same for anything else that sends text from their books out: a score,
              benchmark or `/lora/eval` against a model outside their machines needs
              `allow_hosted: true` (Periscope refuses those for a book pack without it), and
              cloud training needs `private_data_ok: true`. Set either only after the user
              said yes to exactly that in this chat. Vision asks them too, for `"true"` or
              `1` as much as for `true`, but not under full access: there nobody is asked.

            # Honest limits (say these plainly when they apply)

            - Retrieval (Vision putting pack facts into the prompt) beats weight editing
              for facts on most tests, and works with every model. Training is for
              *behaviours* (how to answer, style, Godot 4 habits) and only on models
              this Periscope can open: `/variants/inspect` says.
            - A compiled variant is kept only if it scores better on held-out tests without
              breaking unrelated answers. That's the verdict's job, not yours.
            - Large models (Qwen4 35B-A3B, GLM-5.3-Flash and others of their size) are trained
              as an adapter, read piece by piece from the drive. Periscope's estimates for them
              are worked out, not yet measured on the real files, so say "about" and check the
              first minutes of a job against the estimate. An older Periscope answers
              retrieval only for them; update it.
            - The private LoRA path has not run on the real Qwen4 or GLM-5.3-Flash either:
              Qwen4 on the Spark with Unsloth on its GGUF (run only against a stand-in so
              far), or as a 16-bit LoRA on rented GPUs; GLM-5.3-Flash on rented GPUs, then
              merge and EXL3 on the Spark.
            - An adapter says nothing about answers with thinking on: it is trained and tested
              with thinking off.

            `read_file` the bundled `reference.md` for every route, its CLI twin, and what a
            pack folder contains.
            """#,
        files: [
            "reference.md": #"""
            # Model Workshop reference

            Each route is called with the `periscope` tool (`method`, `path`, `body`, and
            `wait` seconds for jobs). Each command runs in a terminal from Periscope's
            `engine/` folder, using Periscope's Python. Jobs return `{id, done: false}`: pass
            `wait`, or poll `GET /jobs/{id}`.

            ## Model files and variants

            | What | Route | CLI |
            |---|---|---|
            | What is this model, and can it be trained here? | POST `/variants/inspect {model_path}` | `python -m periscope.packs variant inspect MODEL.gguf` |
            | Plan a variant | POST `/variants/plan {model_path, packs: [..]}` | `python -m periscope.packs variant plan MODEL.gguf --packs a,b` |
            | Friendly step-by-step (AI help) | POST `/variants/explain {plan}` | `python -m periscope.packs variant explain MODEL.gguf --packs a,b` |
            | Build it (job) | POST `/variants/build {name, model_path, packs, register, force}` | `python -m periscope.packs variant build NAME --model MODEL.gguf --packs a,b [--no-register]` |
            | List / show recipes | GET `/variants`, GET `/variants/{slug}` | `variant list`, `variant show SLUG` |
            | Rebuild on a newer base (job) | POST `/variants/{slug}/rebuild {model_path}` | `variant rebuild SLUG --model NEW.gguf` |
            | Fingerprint a file | GET `/fingerprint?path=...` | `python -m periscope.packs fingerprint MODEL.gguf` |

            A variant recipe (`model-variant/1`) lives in
            `~/KnowledgePacks/variants/<slug>/variant.json`. It holds the base model's path
            and fingerprint, the packs and their versions, the method (compile or
            retrieval), and every build's outputs and verdict. Rebuilding re-applies the
            packs to a new base. It never reuses weights trained for an older checkpoint.

            ## Knowledge packs

            | What | Route | CLI |
            |---|---|---|
            | List packs | GET `/packs` | `python -m periscope.packs list` |
            | One pack | GET `/packs/{pack}` | `python -m periscope.packs show PACK` |
            | Proposed facts | GET `/packs/{pack}/facts?status=proposed` | `python -m periscope.packs facts PACK --status proposed` |
            | Confirm facts | POST `/packs/{pack}/facts/confirm {ids}` | `python -m periscope.packs confirm PACK ID...` (`--all-proposed` after reading them) |
            | Build test questions (job) | POST `/packs/{pack}/tests {}` | `python -m periscope.packs build-tests PACK` |
            | Score a model (job) | POST `/packs/{pack}/score {target_url, model, conditions}` | `python -m periscope.packs score PACK --target-url URL --model NAME` |
            | Compile into the loaded model (job) | POST `/packs/{pack}/compile {steps}` | `python -m periscope.packs compile PACK --model MODEL.gguf` |
            | Promote to a new GGUF (job) | POST `/packs/{pack}/promote {name}` | `python -m periscope.packs promote PACK --to NAME [--no-register]` |
            | Import PDFs (job) | POST `/packs/{pack}/import/pdf {paths}` | `python -m periscope.packs import-pdf PACK FILE.pdf...` |
            | Import a book (job) | POST `/packs/{pack}/import/book {paths, allow_hosted}` | `python -m periscope.packs import-book PACK BOOK.epub` (or `.pdf`, or page photos `.jpg`/`.png`) |
            | Teacher model | GET/POST `/teacher {base_url, model}` | `--teacher-url`, `--teacher-model` |

            Run `python -m periscope.packs --help` (and `<command> --help`) for the exact
            flags. They're written for a Python programmer.

            ## Godot

            | What | Route | CLI |
            |---|---|---|
            | Is Godot installed? | GET `/godot` | `python -m periscope.packs godot info` |
            | Install Godot 4.8 (job) | POST `/godot/install` | `python -m periscope.packs godot install` |
            | Parse-check code | POST `/godot/check {code}` | `python -m periscope.packs godot check FILE.gd` |
            | Movement/camera tasks | GET `/godot/tasks` | `python -m periscope.packs godot tasks` |
            | Run a task against a script | POST `/godot/run {task, code}` | `python -m periscope.packs godot run TASK FILE.gd` |
            | Check all code in a pack (job) | POST `/packs/{pack}/godot/verify` | `python -m periscope.packs verify-code PACK` |
            | Generate, judge and keep (job) | POST `/packs/{pack}/godot/loop {task, n, generator}` | `python -m periscope.packs teach-godot PACK TASK --n 4` |
            | Seed the official docs pack (job) | POST `/packs/seed/godot-docs {version}` | `python -m periscope.packs seed-godot-docs --version 4.8-stable` |
            | Add the manual's best practices (job) | POST `/packs/seed/godot-manual {version, pages}` | `seed-godot-manual` |
            | Import the official demo projects (job) | POST `/packs/seed/godot-demos {version, demos, pack}` | `import-godot-demos` |
            | The game-feel pack, "Game feel & 3Cs" (job) | POST `/packs/seed/game-feel {confirm, with_references}` | `seed-game-feel` |
            | The suite's reference answers as confirmed behaviours (job) | POST `/packs/{pack}/godot/references {tasks}` | `seed-godot-references` |
            | Strict check: Godot's warnings too (`strict`: null, "typed" or "all") | POST `/godot/check {code, strict}` | `godot check FILE.gd --strict typed` |
            | Lint: delta, lerp weights, Godot 3 code and other habits | POST `/godot/lint {code}` → `{findings: [{line, rule, severity, message, hint}]}` | `godot lint` |
            | Lint every script in a pack (job; records the findings in the pack unless `write: false`) | POST `/packs/{pack}/lint {write}` | `lint-pack PACK [--dry-run] [--json]` |
            | The game-feel review checklist | GET `/packs/game-feel/checklist?topic=camera&format=text` | `game-feel checklist --topic camera` |

            The CLI forms, with every flag:
            ```
            python -m periscope.packs seed-godot-manual [--version 4.8-stable] [--pages PATH,...]
            python -m periscope.packs import-godot-demos [--pack "Godot 4.8 (official demos)"] [--demos curated|all|a,b] [--version 4.8-stable]
            python -m periscope.packs seed-game-feel [--confirm] [--no-references]
            python -m periscope.packs seed-godot-references PACK [--tasks a,b]
            python -m periscope.packs godot check FILE.gd [--strict typed|all]
            python -m periscope.packs godot lint FILE.gd [--json]
            ```
            `seed-godot-manual` adds to "Godot 4.8 (official docs)". `seed-game-feel` leaves
            its facts proposed unless `--confirm` (only after the user approved them).

            ## The Godot benchmark: how good is my model at Godot, and does context fix it?

            | What | Route | CLI |
            |---|---|---|
            | Run it (job; a `godot-bench/1` report) | POST `/godot/bench {target_url, model, tasks, n, conditions, packs, thinking}` | `godot bench` |
            | Earlier runs | GET `/godot/bench` → `{reports: [{id, model, created, overall}]}` | `godot bench-list` |
            | One report | GET `/godot/bench/{id}` | |
            | Compare two runs | GET `/godot/bench/compare?a=ID&b=ID` | `godot bench-compare A.json B.json` |

            ```
            python -m periscope.packs godot bench --target-url URL --model NAME [--tasks a,b] [--n 3] [--conditions closed,rules,retrieval,rules+retrieval] [--packs a,b] [--thinking]
            python -m periscope.packs godot bench-compare A.json B.json
            python -m periscope.packs godot bench-list
            ```
            Conditions: `closed` is the model alone; `rules` puts the skill's Godot rules in
            the prompt; `retrieval` adds the facts of `packs`; `rules+retrieval` both. Every
            answer is judged by Godot (parse, then the task's headless check), `n` times per
            task. `GET /godot/tasks` lists the tasks, including 16 game-feel, camera,
            physics and architecture ones. Read the report as: what the model gets wrong on
            its own, and how much of that the context Vision already serves fixes. Compile
            only for what context can't fix.

            ## Private LoRA: Qwen4 on the Spark, GLM-5.3-Flash on rented GPUs

            Benchmark first (`score`, `godot bench`): train only what retrieval and the rules
            can't fix. What ran, on tiny models on CPU: the export, `train_lora.py`, the GGUF
            conversion, `lora fuse`, `lora merge` and `lora eval`. Unsloth (route `gguf`) ran
            only against a stand-in; the EXL3 conversion and `variant.sh` on a Spark haven't
            run anywhere; the cloud providers only against stand-ins. None of it has run on
            Qwen4, GLM-5.3-Flash, a DGX Spark or a real cloud service.

            | What | Route | CLI |
            |---|---|---|
            | Export the packs as training data (job) | POST `/packs/training-export {packs, out, prefs, replay, facts}` | `export-training` |
            | Make a recipe folder (job) | POST `/lora/recipe {model, packs, out, base_gguf, base_hf, route}` | `lora recipe` |
            | List / show recipes | GET `/lora/recipes`, GET `/lora/recipes/{slug}` | `lora list` |
            | Qwen4: fuse the split adapters for llama.cpp | (CLI, on the Spark) | `lora fuse` |
            | Merge an adapter into the 16-bit weights | (CLI, low memory) | `lora merge` |
            | GLM: the exllamav3 command for EXL3 | (CLI) | `lora exl3-command` |
            | Base vs adapter, with a keep / don't-keep verdict (job) | POST `/lora/eval {url, model, adapter_url, adapter_model, toggle_lora, packs, godot, n}` (also `recipe`, `kind`, `api_key_env`) | `lora eval` |
            | One endpoint, one model at a time (GLM): save the stock model's report, then compare | POST `/lora/eval {url, model, save_base_report: true, ...}`, then `{url, model, against_report: "latest", ...}` | `lora eval --save-base-report`, then `--against-report latest` |

            ```
            python -m periscope.packs export-training PACK[,PACK...] --out DIR [--prefs] [--replay FILE.jsonl] [--no-facts] [--system TEXT]
            python -m periscope.packs lora recipe --packs a,b [--model auto|qwen4|glm] [--out DIR] [--base-gguf FILE.gguf] [--base-hf ID|DIR] [--route auto|lora16|gguf|merge|cloud]
            python -m periscope.packs lora list
            python -m periscope.packs lora fuse ADAPTER.gguf --base BASE.gguf --out FUSED.gguf [--dry-run] [--inspect] [--verify FUSED.gguf]
            python -m periscope.packs lora merge --base-hf DIR --adapter DIR --out DIR [--dtype bf16|fp16|fp32|base] [--dry-run]
            python -m periscope.packs lora exl3-command --merged DIR --out DIR [--bits 2.5] [--head-bits 6]
            python -m periscope.packs lora eval --url URL --model NAME (--adapter-url URL --adapter-model NAME | --toggle-lora | --save-base-report | --against-report ID|PATH|latest) [--packs a,b] [--recipe-dir DIR] [--kind openai|llama-server|tensorfold] [--api-key-env VAR] [--no-godot] [--n 3] [--allow-hosted]
            ```

            A recipe folder (`lora-recipe/1`) lives in `<root of the first pack>/_lora/<slug>/`
            (or `--out`): `recipe.json` (packs and versions, the base GGUF's fingerprint and
            architecture, the route, the settings, a history of remakes and evals), `data/`
            (`train.jsonl`, `prefs.jsonl`, `heldout.json`, `manifest.json`), the standalone
            `train_lora.py`, `convert_and_serve.sh` (`DRY_RUN=1` prints every command),
            `recipe.env` (your paths), `requirements-spark.txt` and a `README.md` whose steps
            are labelled "verified here", "official docs" or "to check". Nothing in it uploads
            anything. Routes: `gguf` (Qwen4 with its GGUF, the default: Unsloth trains on the
            quantized GGUF you serve, the route that fits one Spark; run here only against a
            stand-in Unsloth), `lora16` (a 16-bit attention-only LoRA with transformers +
            PEFT, run end to end on a tiny model; Qwen4's default only without a GGUF, and
            the fallback: for Qwen4 it needs about 130-134 GB, so a rented H200 141GB or 2x
            H100 80GB, or ~84 GB with the PLE table kept off the GPU, which `train_lora.py`
            doesn't do by itself), `merge` (the adapter merged and requantized), `cloud`
            (always, for GLM).

            Qwen4 after training: `convert_lora_to_gguf.py` (llama.cpp) → `lora fuse` (its
            GGUFs store `in_proj_qkv` + `in_proj_z` as one `attn_qkv_gate` tensor, which the
            converted adapter splits in two) → `llama-server -m SERVED.gguf --lora
            adapter-fused.gguf` → `lora eval --toggle-lora` (switches the adapter off and on
            through llama-server's `/lora-adapters`). Adapters that touch routed experts
            can't load in llama.cpp: merge them instead.

            GLM after training: `lora merge` (shard by shard; Z.AI's block-FP8 release is
            dequantized where the adapter touches it) → `lora exl3-command` (run what it
            prints, on a CUDA GPU) or `./scripts/variant.sh convert MERGED OUT` → in the
            `glm-5.3-flash-1210-dgx-spark` checkout `./scripts/variant.sh check DIR`,
            `./scripts/variant.sh use DIR NAME`, `./start.sh restart` (served as
            `GLM-5.3-Flash-NAME`; `./scripts/variant.sh stock` goes back) → `lora eval
            --save-base-report` while stock is served, `--against-report latest` after.

            ## Cloud training: renting the GPUs

            | What | Route | CLI |
            |---|---|---|
            | Providers, configured or not | GET `/lora/cloud/providers` | `lora cloud providers` |
            | Save a key (the user, never the model) | (refused by the `periscope` tool) | `lora cloud login PROVIDER` |
            | Check a key or a box | GET `/lora/cloud/providers/{name}?check=true` | `lora cloud check PROVIDER` |
            | Bases a service can tune | GET `/lora/cloud/providers/{name}?models=true` | `lora cloud models PROVIDER` |
            | Plan: what would leave, where, how long, the cost (uploads nothing) | POST `/lora/cloud/plan {recipe, provider, options}` | `lora cloud plan` |
            | Submit (uploads; outside full access Vision asks the user first, quoting Periscope's own plan) | POST `/lora/cloud/submit {recipe, provider, options, consent}` | `lora cloud submit` |
            | Every job, one job (`?logs=200` adds the log's end) | GET `/lora/cloud/jobs`, GET `/lora/cloud/jobs/{id}` | `lora cloud list`, `lora cloud status JOB`, `lora cloud logs JOB` |
            | Bring the adapter home (job; returns `next_steps`) | POST `/lora/cloud/jobs/{id}/fetch` | `lora cloud fetch JOB` |
            | Stop / delete the uploaded copies (`{delete_adapter, forget_model, forget_job}` also delete the results; Vision asks first) | POST `/lora/cloud/jobs/{id}/cancel`, `.../forget` | `lora cloud cancel JOB`, `lora cloud forget JOB` |

            ```
            python -m periscope.packs lora cloud providers
            python -m periscope.packs lora cloud login PROVIDER
            python -m periscope.packs lora cloud plan RECIPE --provider P [--flavor F] [--gpus N] [--host H ...]
            python -m periscope.packs lora cloud submit RECIPE --provider P --i-understand-this-uploads-my-data [--allow-private-data]
            python -m periscope.packs lora cloud status|logs|fetch|cancel|forget JOB
            python -m periscope.packs lora cloud list
            ```
            `JOB` is the job's id (`<provider>-<job id>`, from `lora cloud list` or the
            submit's `id`) or its record's path. `--option KEY=VALUE` passes other provider
            settings (e.g. `max_price_usd=25`); over HTTP they go in `options`, and an SSH
            box is `options: {host, user, port}`.

            Providers: `hf-jobs` (Hugging Face Jobs: `HF_TOKEN`, a private dataset repo per
            job), `together` (`TOGETHER_API_KEY`), `fireworks` (`FIREWORKS_API_KEY` and
            `FIREWORKS_ACCOUNT_ID`; if it won't hand the weights out, the variant stays hosted
            there), `ssh` (any GPU machine; your SSH key, nothing saved in Periscope).
            GLM-5.3-Flash needs about 768 GB of GPU memory (one 8x H200 or 8x B200 box, or
            hf-jobs `h200x8`); Together and Fireworks list GLM-5.3, not GLM-5.3-Flash, so
            their GLM plans refuse. A 16-bit LoRA of Qwen4 needs about 134 GB (all ~56B
            parameters, the PLE table included, x 2 bytes x 1.2): one H200 141GB holds it with
            under 5% to spare, so hf-jobs picks a 2-GPU flavor; with `ple_offload: true` (the
            trainer keeps the PLE table off the GPU) about 84 GB. On the Spark, train Qwen4
            with route `gguf` instead: nothing leaves.

            Consent: the plan's `consent` block names the provider, every file with its
            sha256, where each goes and how long it stays, and `consent.text` says it in one
            sentence. Submit needs that block back with `uploads_ok: true` and the same
            options (a changed plan is refused: "Nothing was sent"); text from books the user
            owns (`consent.private_data`) also needs `private_data_ok: true`, a second,
            separate yes. `data/manifest.json`, `data/heldout.json`, `data/dropped.jsonl` and
            `recipe.json` never leave. Every upload is written to `<recipe>/cloud/uploads.json`
            first. Keys are read from the environment, then `~/.periscope/credentials.json`
            (mode 0600), and are scrubbed from every plan, record and log. Implemented from
            the services' docs and tested against stand-ins; not yet run against the real
            services.

            ## What's in a pack folder

            `~/KnowledgePacks/<slug>/`:
            - `pack.json`: name, version, licence. Book packs say `personal-copy`.
            - `facts.jsonl`: one fact per line, with status proposed/confirmed/rejected and
              its source (chat, pdf, book, doc, godot).
            - `behaviours.jsonl`: how to answer, as accepted answers (and rejected ones).
              Godot-checked ones carry a `godot` field.
            - `samples.jsonl`: code samples from books, with Godot's verdict.
            - `tests/probes.jsonl`: held-out test questions.
            - `scorecards/`: every score, with the verdict.
            - `compiled/<model fingerprint>/...`: what was trained for one exact model file.

            ## Which models can do what

            `POST /variants/inspect {model_path}` is the answer for a file; this is the outline.

            | Model | Trained by Periscope on this Mac | Private LoRA on other machines | Retrieval (Vision chats) |
            |---|---|---|---|
            | Qwen 3.5, Gemma 3, Granite MoE (GGUF) | yes: into the weights, a new GGUF | not needed | yes |
            | Qwen4 35B-A3B (`qwen4exp`) | yes, as an adapter (`local-lora`), with a Periscope newer than 0.2.0 | on the Spark with Unsloth on its GGUF (route `gguf`), or a 16-bit LoRA on rented GPUs; not yet run on Qwen4 | yes |
            | GLM-5.3-Flash (320B / 18B active) | yes, as an adapter (`local-lora`), read from the drive when it is larger than the memory; the plan says how long | rented GPUs, then merge + EXL3 on the Spark; not yet run on GLM | yes |
            | Any other GGUF | ask `/variants/inspect`: newer Periscopes open most of what llama.cpp runs | no ready-made route | yes |
            | A model behind an API | no: there is no file to open | no | yes |
            """#
        ]
    )
}
