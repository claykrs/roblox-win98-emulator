--!nonstrict
-- InputTests.lua -- roblox/ui/Input.lua mouse buttons, run against a fake
-- UserInputService (Lune has no Roblox engine).

const fs = require("@lune/fs")
const luau = require("@lune/luau")
const InputMap = require("../core/InputMap")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function signal()
	const s = { handlers = {} }
	function s:Connect(fn)
		table.insert(self.handlers, fn)
		return {
			Connected = true,
			Disconnect = function(c)
				c.Connected = false
			end,
		}
	end
	function s:Fire(...)
		for _, fn in self.handlers do
			fn(...)
		end
	end
	return s
end

const Enum = {
	UserInputType = {
		MouseButton1 = "MouseButton1",
		MouseButton2 = "MouseButton2",
		MouseButton3 = "MouseButton3",
		MouseMovement = "MouseMovement",
		Keyboard = "Keyboard",
	},
	MouseBehavior = { Default = "Default", LockCenter = "LockCenter" },
}

-- Builds a fresh Input module bound to a fake UserInputService.
local function setup()
	const uis = {
		InputBegan = signal(),
		InputEnded = signal(),
		InputChanged = signal(),
		WindowFocusReleased = signal(),
		TextBoxFocused = signal(),
		MouseBehavior = "Default",
		MouseIconEnabled = true,
		pressed = {},
	}
	function uis:GetMouseDelta()
		return { X = 0, Y = 0 }
	end
	function uis:IsMouseButtonPressed(inputType)
		return self.pressed[inputType] == true
	end
	function uis:GetFocusedTextBox()
		return nil
	end
	const source = fs.readFile("roblox/ui/Input.lua")
	const chunk = luau.load(source, {
		debugName = "Input",
		environment = {
			game = {
				GetService = function()
					return uis
				end,
			},
			Enum = Enum,
			script = { Parent = { Parent = { Rvpc = { InputMap = InputMap } } } },
			require = function(module)
				return module
			end,
		},
	})
	const Input = chunk()
	const packets = {}
	const machine = {
		mouseMove = function(_, dx, dy, buttons)
			table.insert(packets, { dx, dy, buttons })
		end,
		pressKey = function() end,
		releaseKey = function() end,
	}
	const screen = {
		Parent = {},
		Visible = true,
		AbsolutePosition = { X = 100, Y = 50 },
		AbsoluteSize = { X = 640, Y = 480 },
	}
	const input = Input.new({ captureMouse = false })
	input:Bind(machine)
	input:SetScreen(screen)
	local function mouse(inputType, down, processed, x, y)
		const obj = { UserInputType = inputType, Position = { X = x or 300, Y = y or 200 } }
		uis.pressed[inputType] = down
		if down then
			uis.InputBegan:Fire(obj, processed)
		else
			uis.InputEnded:Fire(obj, processed)
		end
	end
	return input, uis, packets, mouse
end

local function buttons(packets)
	const out = {}
	for _, p in packets do
		table.insert(out, tostring(p[3]))
	end
	return table.concat(out, ",")
end

T("click_on_screen_captures_without_clicking_the_guest", function(expect)
	const input, uis, packets, mouse = setup()
	mouse("MouseButton1", true, true)
	expect(input.Captured, "click on the screen captured the mouse")
	expect(uis.MouseBehavior == "LockCenter", "cursor locked")
	input:Step() -- button still held: not replayed to the guest
	mouse("MouseButton1", false, true)
	input:Step()
	expect(#packets == 0, "capturing click reached the guest: " .. buttons(packets))
end)

T("captured_processed_clicks_reach_the_guest", function(expect)
	const input, _, packets, mouse = setup()
	input:SetCapture(true)
	mouse("MouseButton1", true, true)
	input:Step()
	mouse("MouseButton1", false, true)
	input:Step()
	expect(buttons(packets) == "1,0", "left click: " .. buttons(packets))
	table.clear(packets)
	mouse("MouseButton2", true, true)
	mouse("MouseButton2", false, true)
	input:Step()
	expect(buttons(packets) == "2,0", "right click in one frame: " .. buttons(packets))
end)

T("missed_button_events_are_recovered_by_polling", function(expect)
	const input, uis, packets = setup()
	input:SetCapture(true)
	uis.pressed.MouseButton1 = true
	input:Step()
	uis.pressed.MouseButton1 = false
	input:Step()
	expect(buttons(packets) == "1,0", "polled click: " .. buttons(packets))
end)

T("uncaptured_processed_click_off_screen_is_the_ui's", function(expect)
	const input, _, packets, mouse = setup()
	mouse("MouseButton1", true, true, 10, 10)
	mouse("MouseButton1", false, true, 10, 10)
	expect(not input.Captured, "click off the screen captured")
	expect(#packets == 0, "UI click reached the guest")
end)

T("release_clears_buttons", function(expect)
	const input, _, packets, mouse = setup()
	input:SetCapture(true)
	mouse("MouseButton1", true, true)
	input:SetCapture(false)
	expect(buttons(packets) == "1,0", "release on uncapture: " .. buttons(packets))
end)

T("motion_is_held_while_the_guest_is_busy_and_not_lost", function(expect)
	const input, uis, packets = setup()
	input:SetCapture(true)
	input:Step()
	input:Step() -- the two frames after the cursor is centred are skipped
	const queue = {}
	input.Machine.kbc = { queue = queue }
	for index = 1, 30 do
		queue[index] = {}
	end
	uis.GetMouseDelta = function()
		return { X = 100, Y = 0 }
	end
	input:Step()
	input:Step()
	expect(#packets == 0, "packets piled up behind a full queue")
	table.clear(queue)
	uis.GetMouseDelta = function()
		return { X = 0, Y = 0 }
	end
	input:Step()
	local total = 0
	for _, packet in packets do
		total += packet[1]
	end
	expect(total == 200, "moved " .. total .. " of 200")
end)

T("pending_motion_is_sent_before_a_button_change", function(expect)
	const input, _, packets, mouse = setup()
	input:SetCapture(true)
	input.Machine.kbc = { queue = table.create(30, {}) }
	input:_mouseDelta(5, 0)
	mouse("MouseButton1", true, true)
	expect(#packets == 2, "packet count " .. #packets)
	expect(packets[1][1] == 5 and packets[1][3] == 0, "motion with the button up")
	expect(packets[2][1] == 0 and packets[2][3] == 1, "then the press")
end)

T("leaving_capture_or_focus_releases_held_keys", function(expect)
	for _, leave in { "capture", "focus" } do
		const input, uis = setup()
		const released = {}
		input.Machine.releaseKey = function(_, code)
			table.insert(released, code)
		end
		input:SetCapture(true)
		const key = { UserInputType = "Keyboard", KeyCode = { Name = "LeftShift" } }
		uis.InputBegan:Fire(key, false)
		if leave == "capture" then
			input:SetCapture(false)
		else
			uis.WindowFocusReleased:Fire()
		end
		expect(#released == 1, leave .. ": key still held by the guest")
		uis.InputEnded:Fire(key, false)
		expect(#released == 1 and released[1] == 0x2A, leave .. ": releases " .. #released)
		expect(uis.MouseBehavior == "Default", leave .. ": cursor still locked")
	end
end)

T("capture_is_reasserted_after_a_camera_script", function(expect)
	const input, uis = setup()
	input:SetCapture(true)
	uis.MouseBehavior = "Default"
	input:Step()
	expect(uis.MouseBehavior == "LockCenter", "lock lost")
end)

return TESTS
