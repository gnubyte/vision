import Foundation

// MARK: - Builtin skills: Godot gameplay and the Model Workshop
//
// Generated from the skill folders (SKILL.md plus bundled files). Every GDScript
// file here was run on Godot 4.8 headless: the parse check passes, and
// movement_check.gd passes the good scripts and fails the classic mistakes
// (body-relative movement, 2D up as +Y, Godot 3 code). Edit the text here directly.

extension SkillBuiltin {
    // MARK: - godot-4-gameplay

    static let godotGameplay = BuiltinSkill(
        slug: "godot-4-gameplay",
        skillMarkdown: #"""
            ---
            name: godot-4-gameplay
            description: >-
              Use whenever you write or fix Godot 4 GDScript for player movement, WASD or
              Input Map, cameras (third/first-person, top-down, side view), facing, mouse
              look, or a 2D/3D game's look. Godot's axes (-Z forward, 2D +Y down), Godot 3
              to 4 renames, and a headless check that proves the controls work.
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
            3. Only claim the controls work after the movement check passes. Show the
               user the FAIL lines if it doesn't, then fix the cause (usually the basis).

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
            @onready var model: Node3D = $Model

            var gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity")

            func _ready() -> void:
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
            		model.rotation.y = lerp_angle(model.rotation.y, target_yaw, TURN_SPEED * delta)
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

            const SPEED := 220.0
            const JUMP_VELOCITY := -420.0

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
            		$Sprite2D.flip_h = axis < 0.0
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
            	body.global_position = Vector3(0, 1, 0)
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
            	root.add_child(body)
            	body.global_position = Vector2(0, 0)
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
              Make the user's own private version of a local model (a .gguf on their disk)
              that knows what they want: Godot 4, their books, their answers. Use when they
              ask to teach, train, fine-tune, add knowledge to or rebuild a local model
              (Qwen, GLM, Gemma), or feed it books, PDFs or docs. Uses Periscope.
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
               sentences what it is and which path applies:
               - **compile**: Periscope can open this model, so it can train the packs into a
                 copy of the weights and export a new GGUF (Qwen 3.5, Gemma 3, Granite MoE).
               - **retrieval only**: the model can't be trained here, so Vision serves the
                 pack in every chat and Periscope measures how much that helps. Say WHY,
                 from the `reason` field (e.g. Qwen4 isn't openable in Periscope yet;
                 GLM-5.3-Flash is 320B parameters, too large to train on this hardware).
            3. **What it should know.** `knowledge_search` with an empty query lists the packs.
               Create or choose one. Sources, any mix:
               - Their own answers from chats: `knowledge_add`, or "Teach This Answer to My
                 Models" on a reply. Use `confirmed: true` only when the user explicitly
                 approved the item.
               - Godot's official docs: POST `/packs/seed/godot-docs {version: "4.8-stable"}`
                 (a job). It creates "Godot 4.8 (official docs)" with confirmed facts and
                 ready-made test questions.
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
                 platformer, mouse-look clamp, facing).
            6. **Tests.** A pack needs held-out test questions before anything is trained
               or scored: POST `/packs/{pack}/tests` (needs a teacher model), or use the
               probes the docs pack ships with.
            7. **Plan.** POST `/variants/plan {model_path, packs: [...]}`. Show the `summary`,
               the steps with their commands, and anything `missing`. If the user wants it
               friendlier, POST `/variants/explain {plan}` (AI help through the teacher model).
            8. **Build.** POST `/variants/build {name, model_path, packs, register}` with
               `wait` (it trains, then scores base vs compiled, and promotes only if the
               verdict says it helped). For retrieval-only models it records the recipe and
               trains nothing. That's expected, so say so.
            9. **Report honestly.** Give the verdict and its reasons, the scorecard numbers
               (closed-book / with retrieval / compiled / compiled + retrieval), and the
               output paths (GGUF, Ollama name, Modelfile). If the verdict says "don't
               keep", say the pack still works through retrieval, and suggest more or better
               behaviours or more steps.
            10. **A newer base model came out:** POST `/variants/{slug}/rebuild {model_path}`.
                The same packs are re-applied at their current versions, and both bases are
                recorded. Nothing trained for one checkpoint carries over to another, which
                is why the packs are the permanent copy.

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

            # Honest limits (say these plainly when they apply)

            - Retrieval (Vision putting pack facts into the prompt) beats weight editing
              for facts on most tests, and works with every model. Compiling is for
              *behaviours* (how to answer, style, Godot 4 habits) and only on models
              Periscope can open.
            - A compiled variant is kept only if it scores better on held-out tests without
              breaking unrelated answers. That's the verdict's job, not yours.
            - GLM-5.3-Flash: retrieval only on this hardware. Qwen4 35B-A3B: retrieval now,
              and Periscope's Qwen4 compile backend is a later phase. Small Qwen 3.5 / Gemma 3
              models: the full compile path works today.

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
            | Run a task against a script | (CLI) | `python -m periscope.packs godot run TASK FILE.gd` |
            | Check all code in a pack (job) | POST `/packs/{pack}/godot/verify` | `python -m periscope.packs verify-code PACK` |
            | Generate, judge and keep (job) | POST `/packs/{pack}/godot/loop {task, n, generator}` | `python -m periscope.packs teach-godot PACK TASK --n 4` |
            | Seed the official docs pack (job) | POST `/packs/seed/godot-docs {version}` | `python -m periscope.packs seed-godot-docs --version 4.8-stable` |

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

            ## Which models can do what (today)

            | Model | Compile (train + export) | Retrieval (Vision chats) |
            |---|---|---|
            | Qwen 3.5, Gemma 3, Granite MoE (GGUF) | yes | yes |
            | Qwen4 35B-A3B (`qwen4exp`) | not yet: Periscope can't open it (a later phase) | yes |
            | GLM-5.3-Flash (320B / 18B active) | no: ~314 GB at 8-bit, and its engines have no training path | yes |
            | Any other model Vision can chat with | no | yes |
            """#
        ]
    )
}
