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

return TESTS
