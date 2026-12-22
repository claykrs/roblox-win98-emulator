--!nonstrict
-- Input.lua -- Roblox UserInputService bridge to the RVPC 8042.
--
-- Keyboard events become set-1 make/break codes through InputMap. Keys with an
-- E0 prefix (arrows, Home/End, right Ctrl/Alt, keypad Divide/Enter) use a
-- machine pressExtendedKey/releaseExtendedKey hook when present; otherwise the
-- E0 byte is pushed directly onto Kbc's queue (Kbc only exposes one-byte
-- pressKey), and if no Kbc is reachable the prefix is dropped so the guest sees
-- the keypad alias.
--
-- Mouse movement becomes PS/2 packets through machine:mouseMove. Screen Y grows
-- downward while PS/2 Y grows upward, so the delta is negated by default.
-- Capture is opt-in: while captured the cursor is locked/hidden and relative
-- motion is polled in Step(); releasing capture or losing window focus restores
-- the cursor and sends button-up packets.
--
-- Buttons: Roblox marks a press over the shell's GUI as processed, so an
-- uncaptured press is not the guest's. A left click on the bound screen
-- (SetScreen) captures the mouse instead, as a VM window does, and that click
-- is not forwarded. While captured every press and release goes to the guest,
-- and Step() also polls the button state so a dropped event cannot leave the
-- guest without a click or with a stuck button.
--
-- The first gamepad is the joystick on the guest's gameport: the left stick or
-- the D-pad is X and Y, the right stick the third and fourth axis, and A, B, X
-- and Y are buttons 1 to 4.

const UserInputService = game:GetService("UserInputService")

const InputMap = require(script.Parent.Parent.Rvpc.InputMap)

const Input = {}
Input.__index = Input

-- Motion is held back while this many bytes wait in the 8042, and sent as one
-- larger movement later: a busy guest then neither lags behind a queue of old
-- packets nor loses distance.
const MAX_QUEUED_BYTES = 12

const BUTTON_LEFT = 0x01
const BUTTON_RIGHT = 0x02
const BUTTON_MIDDLE = 0x04

const MOUSE_BUTTONS = {
	[Enum.UserInputType.MouseButton1] = BUTTON_LEFT,
	[Enum.UserInputType.MouseButton2] = BUTTON_RIGHT,
	[Enum.UserInputType.MouseButton3] = BUTTON_MIDDLE,
}

const GAMEPAD = Enum.UserInputType.Gamepad1
const DEAD_ZONE = 0.12
const PAD_BUTTONS = {
	[Enum.KeyCode.ButtonA] = 1,
	[Enum.KeyCode.ButtonB] = 2,
	[Enum.KeyCode.ButtonX] = 4,
	[Enum.KeyCode.ButtonY] = 8,
}

export type Options = {
	enabled: boolean?,
	captureMouse: boolean?,
	clickToCapture: boolean?,
	sensitivity: number?,
	invertY: boolean?,
	onCaptureChanged: ((captured: boolean) -> ())?,
}

export type Input = {
	Machine: any?,
	Enabled: boolean,
	Captured: boolean,
	Bind: (self: Input, machine: any?) -> (),
	SetEnabled: (self: Input, enabled: boolean) -> (),
	SetCapture: (self: Input, captured: boolean) -> (),
	SetScreen: (self: Input, screen: GuiObject?) -> (),
	ToggleCapture: (self: Input) -> boolean,
	Step: (self: Input) -> (),
	ReleaseAll: (self: Input) -> (),
	Destroy: (self: Input) -> (),
}

-- Extended set-1 keys are represented as 0xE0xx. Kbc exposes only one-byte
-- pressKey/releaseKey, so a prefix goes directly onto its queue when the host
-- can (Kbc's queue/irq1 are part of its exported shape). A machine may instead
-- provide pressExtendedKey/releaseExtendedKey; otherwise E0 is stripped and
-- the guest sees the keypad alias.
local function pushExtendedPrefix(kbc: any): boolean
	if type(kbc) ~= "table" or kbc.keyboardEnabled == false then
		return false
	end
	const queue = kbc.queue
	if type(queue) ~= "table" then
		return false
	end
	queue[#queue + 1] = { value = 0xE0, aux = false }
	if type(kbc.config) == "number" and bit32.band(kbc.config, 0x01) ~= 0 then
		kbc.irq1 = true
	end
	return true
end

local function sendKey(machine: any, scancode: number, down: boolean)
	if scancode > 0xFF then
		const hookName = if down then "pressExtendedKey" else "releaseExtendedKey"
		const hook = machine[hookName]
		if type(hook) == "function" then
			hook(machine, scancode)
			return
		end
		pushExtendedPrefix(machine.kbc)
		scancode = scancode % 0x100
	end
	if down then
		machine:pressKey(scancode)
	else
		machine:releaseKey(scancode)
	end
end

local function polledButtons(): number
	local mask = 0
	for inputType, bit in MOUSE_BUTTONS do
		if UserInputService:IsMouseButtonPressed(inputType) then
			mask = bit32.bor(mask, bit)
		end
	end
	return mask
end

-- The four axes (right and down positive) and the buttons of the gamepad.
local function readGamepad(): ({ number }, number)
	const axes = { 0, 0, 0, 0 }
	local buttons = 0
	const pad = { 0, 0 }
	for _, input in UserInputService:GetGamepadState(GAMEPAD) do
		const key = input.KeyCode
		const down = input.UserInputState ~= Enum.UserInputState.End
		if key == Enum.KeyCode.Thumbstick1 or key == Enum.KeyCode.Thumbstick2 then
			if input.Position.Magnitude > DEAD_ZONE then
				const first = if key == Enum.KeyCode.Thumbstick1 then 1 else 3
				axes[first] = input.Position.X
				axes[first + 1] = -input.Position.Y
			end
		elseif down and PAD_BUTTONS[key] then
			buttons += PAD_BUTTONS[key]
		elseif down and key == Enum.KeyCode.DPadLeft then
			pad[1] -= 1
		elseif down and key == Enum.KeyCode.DPadRight then
			pad[1] += 1
		elseif down and key == Enum.KeyCode.DPadUp then
			pad[2] -= 1
		elseif down and key == Enum.KeyCode.DPadDown then
			pad[2] += 1
		end
	end
	for index = 1, 2 do
		if pad[index] ~= 0 then
			axes[index] = pad[index]
		end
	end
	return axes, buttons
end

function Input.new(options: Options?): Input
	const cfg = options or {}
	const self = setmetatable({}, Input) :: any

	self.Machine = nil
	self.Enabled = cfg.enabled ~= false
	self.Captured = false
	self.Sensitivity = cfg.sensitivity or 1
	self.InvertY = cfg.invertY ~= false
	self.OnCaptureChanged = cfg.onCaptureChanged
	self.ClickToCapture = cfg.clickToCapture ~= false
	self.Screen = nil
	self._polled = 0
	self._pressed = {}
	self._buttons = 0
	self._accX = 0
	self._accY = 0
	self._skipMouse = 0
	self._gamepad = false
	self._connections = {}
	self._destroyed = false
	self._savedBehavior = UserInputService.MouseBehavior
	self._savedIcon = UserInputService.MouseIconEnabled
	self._captureSaved = false

	local function track(connection: RBXScriptConnection)
		self._connections[#self._connections + 1] = connection
	end

	track(UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
		self:_onInput(input, processed, true)
	end))
	track(UserInputService.InputEnded:Connect(function(input: InputObject, processed: boolean)
		self:_onInput(input, processed, false)
	end))
	track(UserInputService.InputChanged:Connect(function(input: InputObject, processed: boolean)
		if
			processed
			or not self.Enabled
			or self._destroyed
			or self.Captured
			or input.UserInputType ~= Enum.UserInputType.MouseMovement
		then
			return
		end
		self:_mouseDelta(input.Delta.X, input.Delta.Y)
	end))
	track(UserInputService.WindowFocusReleased:Connect(function()
		self:ReleaseAll()
		self:SetCapture(false)
	end))
	track(UserInputService.TextBoxFocused:Connect(function()
		self:ReleaseAll()
		self:SetCapture(false)
	end))

	self:SetCapture(cfg.captureMouse == true)

	return self
end

function Input.Bind(self: Input, machine: any?)
	if self.Machine == machine then
		return
	end
	self:ReleaseAll()
	self.Machine = machine
end

function Input.SetEnabled(self: Input, enabled: boolean)
	self.Enabled = enabled
	if not enabled then
		self:ReleaseAll()
		self:SetCapture(false)
	end
end

function Input.SetCapture(self: Input, captured: boolean)
	const shouldCapture = captured and self.Enabled and not self._destroyed
	if self.Captured == shouldCapture then
		return
	end
	if not shouldCapture then
		self:ReleaseAll()
	end
	self.Captured = shouldCapture
	self._skipMouse = if shouldCapture then 2 else 0

	if shouldCapture then
		if not self._captureSaved then
			self._savedBehavior = UserInputService.MouseBehavior
			self._savedIcon = UserInputService.MouseIconEnabled
			self._captureSaved = true
		end
		UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
		UserInputService.MouseIconEnabled = false
		-- Buttons already held (the click that captured) are not the guest's.
		self._polled = polledButtons()
	else
		UserInputService.MouseBehavior = self._savedBehavior
		UserInputService.MouseIconEnabled = self._savedIcon
		self._captureSaved = false
	end

	if self.OnCaptureChanged then
		self.OnCaptureChanged(self.Captured)
	end
end

function Input.SetScreen(self: Input, screen: GuiObject?)
	self.Screen = screen
end

function Input.ToggleCapture(self: Input): boolean
	self:SetCapture(not self.Captured)
	return self.Captured
end

function Input.Step(self: Input)
	if not self.Enabled or self._destroyed or not self.Machine then
		return
	end
	self:_pollGamepad()
	if not self.Captured then
		self:_flushMotion(false)
		return
	end
	-- Camera scripts may set the mouse behaviour back.
	if UserInputService.MouseBehavior ~= Enum.MouseBehavior.LockCenter then
		UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
	end
	-- Reconcile with the real button state: only a change since the last poll
	-- counts, so a press and release that both arrived as events this frame
	-- are not undone, and a held capturing click is not replayed.
	const polled = polledButtons()
	if polled ~= self._polled then
		self._polled = polled
		self:_setButtons(polled)
	end
	const delta = UserInputService:GetMouseDelta()
	if self._skipMouse > 0 then
		-- LockCenter warps the cursor to the middle; discard those first deltas.
		self._skipMouse -= 1
		return
	end
	self:_mouseDelta(delta.X, delta.Y)
end

function Input.ReleaseAll(self: Input)
	const machine = self.Machine
	const pressed = self._pressed
	self._pressed = {}
	if machine then
		for scancode in pressed do
			sendKey(machine, scancode, false)
		end
	end
	self:_setButtons(0)
	self._accX = 0
	self._accY = 0
end

function Input.Destroy(self: Input)
	if self._destroyed then
		return
	end
	self:ReleaseAll()
	self:SetCapture(false)
	self._destroyed = true
	self.Machine = nil
	for _, connection in self._connections do
		if connection.Connected then
			connection:Disconnect()
		end
	end
	table.clear(self._connections)
end

function Input._onInput(self: any, input: InputObject, processed: boolean, down: boolean)
	if not self.Enabled or self._destroyed then
		return
	end
	if input.UserInputType == Enum.UserInputType.Keyboard then
		-- Always honour a release: if focus moves while a key is held, the
		-- release can arrive marked processed and must still clear the make.
		-- Roblox marks Tab, Escape and others as processed even when no text box
		-- wants them, so only a focused text box makes a press ours to skip.
		if processed and down and UserInputService:GetFocusedTextBox() ~= nil then
			return
		end
		const scancode = InputMap.scancode(input.KeyCode.Name)
		if scancode then
			self:_key(scancode, down)
		end
		return
	end
	const mask = MOUSE_BUTTONS[input.UserInputType]
	if not mask then
		return
	end
	if down and not self.Captured then
		-- A left click on the emulator screen captures the mouse (and is not
		-- forwarded: the host and guest pointers are not lined up yet).
		if
			self.ClickToCapture
			and mask == BUTTON_LEFT
			and self.Machine
			and self:_overScreen(input.Position)
		then
			self:SetCapture(true)
			return
		end
		-- Otherwise a press over UI belongs to the UI.
		if processed then
			return
		end
	end
	-- While captured the cursor is locked over the shell's full-screen GUI, so
	-- every press arrives processed; the guest owns the mouse then. A release
	-- is always honoured so a guest button never sticks.
	if down then
		self:_setButtons(bit32.bor(self._buttons, mask))
	else
		self:_setButtons(bit32.band(self._buttons, bit32.bnot(mask)))
	end
end

function Input._overScreen(self: any, position: Vector3): boolean
	const screen = self.Screen
	if not screen or not screen.Parent or not screen.Visible then
		return false
	end
	const topLeft = screen.AbsolutePosition
	const size = screen.AbsoluteSize
	return position.X >= topLeft.X
		and position.Y >= topLeft.Y
		and position.X < topLeft.X + size.X
		and position.Y < topLeft.Y + size.Y
end

function Input._key(self: any, scancode: number, down: boolean)
	if down then
		if self._pressed[scancode] then
			return -- Roblox may re-send InputBegan; do not repeat make codes.
		end
		self._pressed[scancode] = true
		if self.Machine then
			sendKey(self.Machine, scancode, true)
		end
	else
		if not self._pressed[scancode] then
			return
		end
		self._pressed[scancode] = nil
		if self.Machine then
			sendKey(self.Machine, scancode, false)
		end
	end
end

function Input._pollGamepad(self: any)
	const connected = UserInputService:GetGamepadConnected(GAMEPAD)
	if connected then
		self.Machine:setJoystick(readGamepad())
	elseif self._gamepad then
		self.Machine:setJoystick(nil)
	end
	self._gamepad = connected
end

function Input._setButtons(self: any, buttons: number)
	if self._buttons == buttons then
		return
	end
	-- Motion up to now belongs to the old button state (a drag ends where the
	-- pointer was, not where the last packet left it).
	self:_flushMotion(true)
	self._buttons = buttons
	if self.Machine then
		self.Machine:mouseMove(0, 0, buttons)
	end
end

function Input._mouseDelta(self: any, dx: number, dy: number)
	if not self.Machine then
		return
	end
	self._accX += dx * self.Sensitivity
	self._accY += (if self.InvertY then -dy else dy) * self.Sensitivity
	self:_flushMotion(false)
end

-- Send the whole-pixel part of the accumulated motion. Kbc clamps each packet to
-- one signed byte, so a big host delta becomes several packets.
function Input._flushMotion(self: any, force: boolean)
	const machine = self.Machine
	if not machine then
		return
	end
	const queue = machine.kbc and machine.kbc.queue
	if not force and queue and #queue >= MAX_QUEUED_BYTES then
		return
	end
	local dx = if self._accX >= 0 then math.floor(self._accX) else math.ceil(self._accX)
	local dy = if self._accY >= 0 then math.floor(self._accY) else math.ceil(self._accY)
	self._accX -= dx
	self._accY -= dy
	while dx ~= 0 or dy ~= 0 do
		const stepX = math.clamp(dx, -127, 127)
		const stepY = math.clamp(dy, -127, 127)
		machine:mouseMove(stepX, stepY, self._buttons)
		dx -= stepX
		dy -= stepY
	end
end

return Input
