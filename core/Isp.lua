--!strict
-- Isp.lua -- small host-side ISP for the NE2000 link.
--
-- The ISP terminates Ethernet/ARP, IPv4, ICMP echo, DHCP, DNS, TCP and a
-- minimal HTTP/1.0 server for a private 10.0.2.0/24 network. It has no Roblox
-- or host socket dependency: attach() a NE2000 and it consumes transmitted
-- frames and injects replies. Replies the NIC has no ring space for wait in a
-- queue until it does. A lost segment is sent again after three duplicate ACKs,
-- or by tick(), which a host may call for that and for idle cleanup.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Isp = {}
Isp.__index = Isp

const ETH_ARP = 0x0806
const ETH_IPV4 = 0x0800
const IP_ICMP = 1
const IP_UDP = 17
const IP_TCP = 6

const TCP_FIN = 0x01
const TCP_SYN = 0x02
const TCP_RST = 0x04
const TCP_PSH = 0x08
const TCP_ACK = 0x10

const TCP_HTTP_PORT = 80
const TCP_WINDOW = 0xFFFF
const DEFAULT_MSS = 536 -- RFC 1122, when the SYN carries no MSS option
const MAX_MSS = 1460
const MAX_REQUEST = 65536 -- bytes of request head kept per connection
const MAX_QUEUED_FRAMES = 256
const WEB_IP = { 10, 0, 2, 80 } -- every DNS name resolves here
const DEFAULT_HTTP_BODY = "<html><body><h1>RVPC virtual ISP</h1></body></html>"

export type HttpRequest = {
	method: string,
	path: string,
	version: string,
	headers: { [string]: string },
}

export type HttpResponse = {
	status: number?,
	body: string?,
	contentType: string?,
}

export type TcpConnection = {
	guestIp: Ip,
	guestPort: number,
	serverIp: Ip,
	serverPort: number,
	state: string,
	sndUna: number,
	sndNxt: number,
	sndWnd: number,
	rcvNxt: number,
	guestWnd: number,
	requestText: string,
	httpSent: boolean,
	lastActivity: number,
	mss: number?,
	sendText: string?, -- response being sent
	sendSeq: number?, -- sequence number of its first byte
	finSent: boolean?,
	duplicateAcks: number?,
}

export type Config = {
	mac: string?,
	ip: string?,
	netmask: string?,
	dns: string?,
	clientIp: string?,
	hostname: string?,
	httpBody: string?,
	httpContentType: string?,
	httpHandler: ((request: HttpRequest) -> HttpResponse)?,
}

type Ip = { number }
type Mac = { number }

export type Isp = typeof(setmetatable(
	{} :: {
		mac: Mac,
		ip: Ip,
		netmask: Ip,
		dns: Ip,
		clientIp: Ip,
		hostname: string,
		nic: any,
		arp: { [string]: Mac },
		frames: { buffer }, -- waiting for receive ring space
		nextId: number,
		tcp: { [string]: TcpConnection },
		nextTcpSeq: number,
		now: number,
		httpBody: string,
		httpContentType: string,
		httpHandler: ((request: HttpRequest) -> HttpResponse)?,
		new: (config: Config?) -> Isp,
		attach: (self: Isp, nic: any) -> (),
		receive: (self: Isp, frame: buffer) -> (),
		setHttpHandler: (self: Isp, handler: ((request: HttpRequest) -> HttpResponse)?) -> (),
		tick: (self: Isp, now: number?) -> (),
		macString: (self: Isp) -> string,
		ipString: (self: Isp) -> string,
	},
	Isp
))

local function parseMac(text: string?): Mac
	const source = text or "52:54:00:12:34:56"
	const out: Mac = { 0x52, 0x54, 0, 0x12, 0x34, 0x56 }
	local index = 0
	for part in string.gmatch(source, "[^:%-]+") do
		if index < 6 then
			out[index + 1] = band(tonumber(part, 16) or 0, 0xFF)
			index += 1
		end
	end
	return out
end

local function macString(mac: Mac): string
	return string.format(
		"%02X:%02X:%02X:%02X:%02X:%02X",
		mac[1],
		mac[2],
		mac[3],
		mac[4],
		mac[5],
		mac[6]
	)
end

local function parseIp(text: string?): Ip
	const source = text or "10.0.2.2"
	const out: Ip = { 10, 0, 2, 2 }
	local index = 0
	for part in string.gmatch(source, "%d+") do
		if index < 4 then
			out[index + 1] = band(tonumber(part) or 0, 0xFF)
			index += 1
		end
	end
	return out
end

local function ipString(ip: Ip): string
	return ("%d.%d.%d.%d"):format(ip[1], ip[2], ip[3], ip[4])
end

local function sameIp(a: Ip, b: Ip): boolean
	return a[1] == b[1] and a[2] == b[2] and a[3] == b[3] and a[4] == b[4]
end

local function sameMac(a: Mac, b: Mac): boolean
	for index = 1, 6 do
		if a[index] ~= b[index] then
			return false
		end
	end
	return true
end

local function readMac(buf: buffer, offset: number): Mac
	return {
		buffer.readu8(buf, offset),
		buffer.readu8(buf, offset + 1),
		buffer.readu8(buf, offset + 2),
		buffer.readu8(buf, offset + 3),
		buffer.readu8(buf, offset + 4),
		buffer.readu8(buf, offset + 5),
	}
end

local function writeMac(buf: buffer, offset: number, mac: Mac)
	for index = 1, 6 do
		buffer.writeu8(buf, offset + index - 1, mac[index])
	end
end

local function readIp(buf: buffer, offset: number): Ip
	return {
		buffer.readu8(buf, offset),
		buffer.readu8(buf, offset + 1),
		buffer.readu8(buf, offset + 2),
		buffer.readu8(buf, offset + 3),
	}
end

local function writeIp(buf: buffer, offset: number, ip: Ip)
	for index = 1, 4 do
		buffer.writeu8(buf, offset + index - 1, ip[index])
	end
end

local function readBE16(buf: buffer, offset: number): number
	return bor(lshift(buffer.readu8(buf, offset), 8), buffer.readu8(buf, offset + 1))
end

local function writeBE16(buf: buffer, offset: number, value: number)
	buffer.writeu8(buf, offset, band(rshift(value, 8), 0xFF))
	buffer.writeu8(buf, offset + 1, band(value, 0xFF))
end

local function readBE32(buf: buffer, offset: number): number
	return bor(
		lshift(buffer.readu8(buf, offset), 24),
		lshift(buffer.readu8(buf, offset + 1), 16),
		lshift(buffer.readu8(buf, offset + 2), 8),
		buffer.readu8(buf, offset + 3)
	)
end

local function writeBE32(buf: buffer, offset: number, value: number)
	buffer.writeu8(buf, offset, band(rshift(value, 24), 0xFF))
	buffer.writeu8(buf, offset + 1, band(rshift(value, 16), 0xFF))
	buffer.writeu8(buf, offset + 2, band(rshift(value, 8), 0xFF))
	buffer.writeu8(buf, offset + 3, band(value, 0xFF))
end

local function checksum(buf: buffer, offset: number, length: number): number
	local sum = 0
	local index = 0
	while index + 1 < length do
		sum += readBE16(buf, offset + index)
		index += 2
	end
	if index < length then
		sum += lshift(buffer.readu8(buf, offset + index), 8)
	end
	while sum > 0xFFFF do
		sum = band(sum, 0xFFFF) + rshift(sum, 16)
	end
	return band(bit32.bnot(sum), 0xFFFF)
end

local function broadcastMac(): Mac
	return { 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF }
end

function Isp.new(config: Config?): Isp
	const cfg: Config = config or {}
	const self = setmetatable({}, Isp) :: any
	self.mac = parseMac(cfg.mac)
	self.ip = parseIp(cfg.ip)
	self.netmask = parseIp(cfg.netmask or "255.255.255.0")
	self.dns = parseIp(cfg.dns or "10.0.2.3")
	self.clientIp = parseIp(cfg.clientIp or "10.0.2.15")
	self.hostname = cfg.hostname or "rvpc.local"
	self.nic = nil
	self.frames = {}
	self.arp = {
		[ipString(self.ip)] = self.mac,
		[ipString(self.dns)] = self.mac,
		[ipString(WEB_IP)] = self.mac,
	}
	self.nextId = 1
	self.tcp = {}
	self.nextTcpSeq = 0x10000000
	self.now = 0
	self.httpBody = cfg.httpBody or DEFAULT_HTTP_BODY
	self.httpContentType = cfg.httpContentType or "text/html"
	self.httpHandler = cfg.httpHandler
	return self
end

function Isp.setHttpHandler(self: Isp, handler: ((request: HttpRequest) -> HttpResponse)?)
	self.httpHandler = handler
end

local resend: (self: Isp, conn: TcpConnection, destMac: Mac) -> ()

function Isp.tick(self: Isp, now: number?)
	self.now = now or (self.now + 1)
	for key, connection in pairs(self.tcp) do
		const age = self.now - connection.lastActivity
		if connection.state == "closed" or (connection.state == "time_wait" and age > 60) then
			self.tcp[key] = nil
		elseif connection.sendText and connection.sndUna ~= connection.sndNxt and age > 2 then
			const guestMac = self.arp[ipString(connection.guestIp)]
			if guestMac then
				connection.lastActivity = self.now
				resend(self, connection, guestMac)
			end
		end
	end
end

function Isp.macString(self: Isp): string
	return macString(self.mac)
end

function Isp.ipString(self: Isp): string
	return ipString(self.ip)
end

local function flushFrames(self: Isp)
	const nic = self.nic
	while true do
		const frame = self.frames[1]
		if not frame or not nic:canReceive(buffer.len(frame)) then
			return
		end
		table.remove(self.frames, 1)
		nic:receive(frame)
	end
end

-- Attach a device with `receive(frame)` (NE2000) and consume its transmit
-- callback. The callback signature is device.transmit(frame).
function Isp.attach(self: Isp, nic: any)
	self.nic = nic
	nic.transmit = function(frame: buffer)
		self:receive(frame)
	end
	nic.ready = function()
		flushFrames(self)
	end
end

local function sendEther(self: Isp, dest: Mac, etherType: number, payload: buffer)
	if not self.nic then
		return
	end
	const frame = buffer.create(14 + buffer.len(payload))
	writeMac(frame, 0, dest)
	writeMac(frame, 6, self.mac)
	writeBE16(frame, 12, etherType)
	buffer.copy(frame, 14, payload, 0, buffer.len(payload))
	if self.nic.canReceive then
		if #self.frames < MAX_QUEUED_FRAMES then
			self.frames[#self.frames + 1] = frame
		end
		flushFrames(self)
	else
		self.nic:receive(frame)
	end
end

-- The gateway, the DNS server and the web server all live in this object.
local function servesIp(self: Isp, ip: Ip): boolean
	return sameIp(ip, self.ip) or sameIp(ip, self.dns) or sameIp(ip, WEB_IP)
end

local function sendIpv4(
	self: Isp,
	destMac: Mac,
	srcIp: Ip,
	destIp: Ip,
	protocol: number,
	payload: buffer
)
	const total = 20 + buffer.len(payload)
	const packet = buffer.create(total)
	buffer.writeu8(packet, 0, 0x45)
	buffer.writeu8(packet, 1, 0)
	writeBE16(packet, 2, total)
	writeBE16(packet, 4, self.nextId)
	self.nextId = band(self.nextId + 1, 0xFFFF)
	writeBE16(packet, 6, 0x4000)
	buffer.writeu8(packet, 8, 64)
	buffer.writeu8(packet, 9, protocol)
	writeIp(packet, 12, srcIp)
	writeIp(packet, 16, destIp)
	writeBE16(packet, 10, 0)
	writeBE16(packet, 10, checksum(packet, 0, 20))
	buffer.copy(packet, 20, payload, 0, buffer.len(payload))
	sendEther(self, destMac, ETH_IPV4, packet)
end

local function sendUdp(
	self: Isp,
	destMac: Mac,
	srcIp: Ip,
	destIp: Ip,
	srcPort: number,
	dstPort: number,
	payload: buffer
)
	const udp = buffer.create(8 + buffer.len(payload))
	writeBE16(udp, 0, srcPort)
	writeBE16(udp, 2, dstPort)
	writeBE16(udp, 4, 8 + buffer.len(payload))
	writeBE16(udp, 6, 0)
	buffer.copy(udp, 8, payload, 0, buffer.len(payload))
	sendIpv4(self, destMac, srcIp, destIp, IP_UDP, udp)
end

local function handleArp(self: Isp, frame: buffer)
	if buffer.len(frame) < 42 then
		return
	end
	const payload = 14
	const op = readBE16(frame, payload + 6)
	const senderMac = readMac(frame, payload + 8)
	const senderIp = readIp(frame, payload + 14)
	const targetIp = readIp(frame, payload + 24)
	self.arp[ipString(senderIp)] = senderMac
	if op ~= 1 or not servesIp(self, targetIp) then
		return
	end
	const reply = buffer.create(28)
	writeBE16(reply, 0, 1)
	writeBE16(reply, 2, ETH_IPV4)
	buffer.writeu8(reply, 4, 6)
	buffer.writeu8(reply, 5, 4)
	writeBE16(reply, 6, 2)
	writeMac(reply, 8, self.mac)
	writeIp(reply, 14, targetIp)
	writeMac(reply, 18, senderMac)
	writeIp(reply, 24, senderIp)
	sendEther(self, senderMac, ETH_ARP, reply)
end

local function handleIcmp(self: Isp, srcMac: Mac, srcIp: Ip, destIp: Ip, payload: buffer)
	if buffer.len(payload) < 8 or buffer.readu8(payload, 0) ~= 8 then
		return
	end
	const reply = buffer.create(buffer.len(payload))
	buffer.copy(reply, 0, payload, 0, buffer.len(payload))
	buffer.writeu8(reply, 0, 0)
	buffer.writeu8(reply, 1, 0)
	writeBE16(reply, 2, 0)
	writeBE16(reply, 2, checksum(reply, 0, buffer.len(reply)))
	sendIpv4(self, srcMac, destIp, srcIp, IP_ICMP, reply)
end

local function dhcpReply(self: Isp, srcMac: Mac, payload: buffer, messageType: number)
	if buffer.len(payload) < 240 then
		return
	end
	const xid = readBE32(payload, 4)
	const flags = readBE16(payload, 10)
	const clientMac = readMac(payload, 28)
	const reply = buffer.create(300)
	buffer.writeu8(reply, 0, 2)
	buffer.writeu8(reply, 1, 1)
	buffer.writeu8(reply, 2, 6)
	buffer.writeu8(reply, 3, 0)
	writeBE32(reply, 4, xid)
	writeBE16(reply, 8, 0)
	writeBE16(reply, 10, flags)
	writeIp(reply, 12, { 0, 0, 0, 0 })
	writeIp(reply, 16, self.clientIp)
	writeIp(reply, 20, self.ip)
	writeIp(reply, 24, { 0, 0, 0, 0 })
	writeMac(reply, 28, clientMac)
	writeBE32(reply, 236, 0x63825363)
	local offset = 240
	local function option(code: number, value: string)
		buffer.writeu8(reply, offset, code)
		buffer.writeu8(reply, offset + 1, #value)
		for index = 1, #value do
			buffer.writeu8(reply, offset + 1 + index, string.byte(value, index) :: number)
		end
		offset += 2 + #value
	end
	option(53, string.char(messageType))
	option(54, string.char(self.ip[1], self.ip[2], self.ip[3], self.ip[4]))
	option(51, string.char(0, 0, 0x0E, 0x10))
	option(1, string.char(self.netmask[1], self.netmask[2], self.netmask[3], self.netmask[4]))
	option(3, string.char(self.ip[1], self.ip[2], self.ip[3], self.ip[4]))
	option(6, string.char(self.dns[1], self.dns[2], self.dns[3], self.dns[4]))
	option(15, self.hostname)
	buffer.writeu8(reply, offset, 0xFF) -- END
	offset += 1
	const out = buffer.create(offset)
	buffer.copy(out, 0, reply, 0, offset)
	sendUdp(self, srcMac, self.ip, { 255, 255, 255, 255 }, 67, 68, out)
end

local function handleDhcp(self: Isp, srcMac: Mac, payload: buffer)
	if buffer.len(payload) < 240 or buffer.readu8(payload, 0) ~= 1 then
		return
	end
	local messageType = 0
	local offset = 240
	const size = buffer.len(payload)
	while offset < size do
		const code = buffer.readu8(payload, offset)
		if code == 0 then -- PAD is a single byte
			offset += 1
			continue
		end
		if code == 0xFF or offset + 1 >= size then
			break
		end
		const length = buffer.readu8(payload, offset + 1)
		if offset + 2 + length > size then
			break
		end
		if code == 53 and length >= 1 then
			messageType = buffer.readu8(payload, offset + 2)
			break
		end
		offset += 2 + length
	end
	if messageType == 1 then
		dhcpReply(self, srcMac, payload, 2) -- OFFER
	elseif messageType == 3 then
		dhcpReply(self, srcMac, payload, 5) -- ACK
	end
end

local function readDnsName(buf: buffer, offset: number): (string, number)
	local labels: { string } = {}
	local cursor = offset
	while cursor < buffer.len(buf) do
		const length = buffer.readu8(buf, cursor)
		if length == 0 then
			cursor += 1
			break
		end
		if band(length, 0xC0) == 0xC0 then
			cursor += 2
			break
		end
		if cursor + 1 + length > buffer.len(buf) then
			break
		end
		local label = ""
		for index = 1, length do
			label ..= string.char(buffer.readu8(buf, cursor + index))
		end
		labels[#labels + 1] = label
		cursor += 1 + length
	end
	return table.concat(labels, "."), cursor
end

local function handleDns(
	self: Isp,
	srcMac: Mac,
	srcIp: Ip,
	destIp: Ip,
	srcPort: number,
	payload: buffer
)
	if buffer.len(payload) < 12 then
		return
	end
	const question, questionEnd = readDnsName(payload, 12)
	if question == "" or questionEnd + 4 > buffer.len(payload) then
		return
	end
	const qtype = readBE16(payload, questionEnd)
	if qtype ~= 1 then
		return
	end
	const answerStart = questionEnd + 4
	const answer = buffer.create(answerStart + 16)
	buffer.copy(answer, 0, payload, 0, answerStart)
	writeBE16(answer, 2, 0x8180)
	writeBE16(answer, 4, 1)
	writeBE16(answer, 6, 1)
	writeBE16(answer, 8, 0)
	writeBE16(answer, 10, 0)
	buffer.writeu8(answer, answerStart, 0xC0)
	buffer.writeu8(answer, answerStart + 1, 0x0C)
	writeBE16(answer, answerStart + 2, 1)
	writeBE16(answer, answerStart + 4, 1)
	writeBE32(answer, answerStart + 6, 60)
	writeBE16(answer, answerStart + 10, 4)
	writeIp(answer, answerStart + 12, WEB_IP)
	sendUdp(self, srcMac, destIp, srcIp, 53, srcPort, answer)
end

local function seqAdd(seq: number, count: number): number
	return band(seq + count, 0xFFFFFFFF)
end

local function seqLess(a: number, b: number): boolean
	return band(a - b, 0xFFFFFFFF) > 0x80000000
end

local function tcpChecksum(srcIp: Ip, dstIp: Ip, segment: buffer): number
	const length = buffer.len(segment)
	const pseudo = buffer.create(12 + length)
	writeIp(pseudo, 0, srcIp)
	writeIp(pseudo, 4, dstIp)
	buffer.writeu8(pseudo, 8, 0)
	buffer.writeu8(pseudo, 9, IP_TCP)
	writeBE16(pseudo, 10, length)
	buffer.copy(pseudo, 12, segment, 0, length)
	return checksum(pseudo, 0, 12 + length)
end

local function sendTcp(
	self: Isp,
	destMac: Mac,
	srcIp: Ip,
	destIp: Ip,
	srcPort: number,
	dstPort: number,
	seq: number,
	ack: number,
	flags: number,
	window: number,
	payload: buffer
)
	const segment = buffer.create(20 + buffer.len(payload))
	writeBE16(segment, 0, srcPort)
	writeBE16(segment, 2, dstPort)
	writeBE32(segment, 4, seq)
	writeBE32(segment, 8, ack)
	buffer.writeu8(segment, 12, 0x50)
	buffer.writeu8(segment, 13, flags)
	writeBE16(segment, 14, window)
	writeBE16(segment, 16, 0)
	writeBE16(segment, 18, 0)
	buffer.copy(segment, 20, payload, 0, buffer.len(payload))
	writeBE16(segment, 16, tcpChecksum(srcIp, destIp, segment))
	sendIpv4(self, destMac, srcIp, destIp, IP_TCP, segment)
end

-- Send a segment of an open connection at sequence `seq`.
local function sendSegment(
	self: Isp,
	conn: TcpConnection,
	destMac: Mac,
	seq: number,
	flags: number,
	payload: buffer?
)
	sendTcp(
		self,
		destMac,
		conn.serverIp,
		conn.guestIp,
		conn.serverPort,
		conn.guestPort,
		seq,
		conn.rcvNxt,
		flags,
		TCP_WINDOW,
		payload or buffer.create(0)
	)
end

local function connectionKey(
	guestIp: Ip,
	guestPort: number,
	serverIp: Ip,
	serverPort: number
): string
	return ("%s:%d->%s:%d"):format(ipString(guestIp), guestPort, ipString(serverIp), serverPort)
end

local REASONS: { [number]: string } = {
	[200] = "OK",
	[400] = "Bad Request",
	[404] = "Not Found",
	[405] = "Method Not Allowed",
	[500] = "Internal Server Error",
}

local function defaultHttpResponse(self: Isp, request: HttpRequest): HttpResponse
	if request.method ~= "GET" and request.method ~= "HEAD" then
		return { status = 405, body = "Method Not Allowed", contentType = "text/plain" }
	end
	if request.path == "/" or request.path == "/index.html" then
		return { status = 200, body = self.httpBody, contentType = self.httpContentType }
	end
	return { status = 404, body = "Not Found", contentType = "text/plain" }
end

local function buildHttpResponse(self: Isp, request: HttpRequest): string
	local response: HttpResponse
	if self.httpHandler then
		response = self.httpHandler(request)
	else
		response = defaultHttpResponse(self, request)
	end
	const status = response.status or 200
	const body = response.body or ""
	const contentType = response.contentType or "text/html"
	const reason = REASONS[status] or "Error"
	local text = ("HTTP/1.0 %d %s\r\n"):format(status, reason)
	text ..= ("Content-Type: %s\r\n"):format(contentType)
	text ..= ("Content-Length: %d\r\n"):format(#body)
	text ..= "Connection: close\r\n\r\n"
	if request.method ~= "HEAD" then
		text ..= body
	end
	return text
end

-- Send as much of the response as the guest's window allows, in segments of at
-- most its MSS, then the FIN.
local function pumpResponse(self: Isp, conn: TcpConnection, destMac: Mac)
	const text = conn.sendText
	const start = conn.sendSeq
	if not text or not start or conn.finSent then
		return
	end
	const mss = conn.mss or DEFAULT_MSS
	while true do
		const offset = band(conn.sndNxt - start, 0xFFFFFFFF)
		const left = #text - offset
		if left <= 0 then
			break
		end
		const inFlight = band(conn.sndNxt - conn.sndUna, 0xFFFFFFFF)
		const size = math.min(left, mss, conn.guestWnd - inFlight)
		if size <= 0 then
			return -- the next ACK opens the window
		end
		const last = size == left
		sendSegment(
			self,
			conn,
			destMac,
			conn.sndNxt,
			if last then bor(TCP_ACK, TCP_PSH) else TCP_ACK,
			buffer.fromstring(string.sub(text, offset + 1, offset + size))
		)
		conn.sndNxt = seqAdd(conn.sndNxt, size)
	end
	sendSegment(self, conn, destMac, conn.sndNxt, bor(TCP_ACK, TCP_FIN))
	conn.sndNxt = seqAdd(conn.sndNxt, 1)
	conn.finSent = true
end

-- Go back to the first unacknowledged byte.
function resend(self: Isp, conn: TcpConnection, destMac: Mac)
	conn.sndNxt = conn.sndUna
	conn.finSent = false
	pumpResponse(self, conn, destMac)
end

local function sendHttpResponse(self: Isp, conn: TcpConnection, destMac: Mac, text: string)
	conn.sendText = text
	conn.sendSeq = conn.sndNxt
	conn.state = "fin_wait"
	conn.httpSent = true
	conn.requestText = ""
	conn.lastActivity = self.now
	pumpResponse(self, conn, destMac)
end

local function processHttp(self: Isp, conn: TcpConnection, destMac: Mac): boolean
	if conn.httpSent then
		return false
	end
	const marker = string.find(conn.requestText, "\r\n\r\n", 1, true)
	if not marker and #conn.requestText < MAX_REQUEST then
		return false
	end
	const head = if marker then string.sub(conn.requestText, 1, marker - 1) else ""
	const requestLine = string.match(head, "^([^\r\n]*)") or ""
	const headerText = string.match(head, "^[^\r\n]*\r?\n(.*)$") or ""
	const method, rawPath, version = string.match(requestLine, "^(%S+)%s+(%S+)%s+(%S+)")
	if not method or not rawPath or not version then
		-- A malformed request still gets a deterministic HTTP error.
		const response =
			"HTTP/1.0 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad Request"
		sendHttpResponse(self, conn, destMac, response)
		return true
	end
	const headers: { [string]: string } = {}
	for line in string.gmatch(headerText or "", "([^\r\n]+)") do
		const name, value = string.match(line, "^([^:]+):%s*(.*)$")
		if name then
			headers[string.lower(name)] = value
		end
	end
	local path = string.match(rawPath, "^[^?]*") or rawPath
	const request: HttpRequest = {
		method = string.upper(method),
		path = path,
		version = version,
		headers = headers,
	}
	const text = buildHttpResponse(self, request)
	sendHttpResponse(self, conn, destMac, text)
	return true
end

local function sendAck(self: Isp, conn: TcpConnection, destMac: Mac)
	sendSegment(self, conn, destMac, conn.sndNxt, TCP_ACK)
end

-- The MSS option of a SYN, bounded to what one Ethernet frame carries.
local function readMss(segment: buffer, dataOffset: number): number
	local offset = 20
	while offset < dataOffset do
		const kind = buffer.readu8(segment, offset)
		if kind == 1 then
			offset += 1
			continue
		end
		if kind == 0 or offset + 1 >= dataOffset then
			break
		end
		const length = buffer.readu8(segment, offset + 1)
		if length < 2 or offset + length > dataOffset then
			break
		end
		if kind == 2 and length == 4 then
			return math.clamp(readBE16(segment, offset + 2), 64, MAX_MSS)
		end
		offset += length
	end
	return DEFAULT_MSS
end

local function sendReset(self: Isp, srcMac: Mac, srcIp: Ip, destIp: Ip, payload: buffer)
	if buffer.len(payload) < 20 then
		return
	end
	const srcPort = readBE16(payload, 0)
	const dstPort = readBE16(payload, 2)
	const seq = readBE32(payload, 4)
	const ack = readBE32(payload, 8)
	const dataOffset = rshift(buffer.readu8(payload, 12), 4) * 4
	const flags = buffer.readu8(payload, 13)
	const dataLength = math.max(0, buffer.len(payload) - dataOffset)
	local seqOut, ackOut, flagsOut
	if band(flags, TCP_ACK) ~= 0 then
		seqOut, ackOut, flagsOut = ack, 0, TCP_RST
	else
		const consumed = dataLength
			+ (if band(flags, TCP_SYN) ~= 0 then 1 else 0)
			+ (if band(flags, TCP_FIN) ~= 0 then 1 else 0)
		seqOut, ackOut, flagsOut = 0, seqAdd(seq, consumed), bor(TCP_RST, TCP_ACK)
	end
	sendTcp(
		self,
		srcMac,
		destIp,
		srcIp,
		dstPort,
		srcPort,
		seqOut,
		ackOut,
		flagsOut,
		TCP_WINDOW,
		buffer.create(0)
	)
end

local function handleTcp(self: Isp, srcMac: Mac, srcIp: Ip, destIp: Ip, payload: buffer)
	if buffer.len(payload) < 20 then
		return
	end
	const srcPort = readBE16(payload, 0)
	const dstPort = readBE16(payload, 2)
	const seq = readBE32(payload, 4)
	const ack = readBE32(payload, 8)
	const dataOffset = rshift(buffer.readu8(payload, 12), 4) * 4
	if dataOffset < 20 or dataOffset > buffer.len(payload) then
		return
	end
	const flags = buffer.readu8(payload, 13)
	const window = readBE16(payload, 14)
	if tcpChecksum(srcIp, destIp, payload) ~= 0 then
		return
	end
	const dataLength = buffer.len(payload) - dataOffset
	const data = buffer.create(dataLength)
	if dataLength > 0 then
		buffer.copy(data, 0, payload, dataOffset, dataLength)
	end
	const key = connectionKey(srcIp, srcPort, destIp, dstPort)
	local conn = self.tcp[key]
	if band(flags, TCP_RST) ~= 0 then
		if conn then
			self.tcp[key] = nil
		end
		return
	end
	if
		conn
		and band(flags, TCP_SYN) ~= 0
		and (conn.state == "time_wait" or conn.state == "closed")
	then
		conn = nil :: any -- a new connection reuses the port
	end
	if not conn then
		if band(flags, TCP_SYN) ~= 0 and dstPort == TCP_HTTP_PORT then
			const serverSeq = self.nextTcpSeq
			self.nextTcpSeq = seqAdd(self.nextTcpSeq, 0x10000)
			const created: TcpConnection = {
				guestIp = srcIp,
				guestPort = srcPort,
				serverIp = destIp,
				serverPort = dstPort,
				state = "syn_received",
				sndUna = serverSeq,
				sndNxt = seqAdd(serverSeq, 1),
				sndWnd = TCP_WINDOW,
				rcvNxt = seqAdd(seq, 1),
				guestWnd = window,
				requestText = "",
				httpSent = false,
				lastActivity = self.now,
				mss = readMss(payload, dataOffset),
			}
			self.tcp[key] = created
			sendSegment(self, created, srcMac, serverSeq, bor(TCP_SYN, TCP_ACK))
			return
		end
		sendReset(self, srcMac, srcIp, destIp, payload)
		return
	end
	conn.lastActivity = self.now
	conn.guestWnd = window
	if conn.state == "syn_received" then
		if band(flags, TCP_SYN) ~= 0 then
			sendSegment(self, conn, srcMac, conn.sndUna, bor(TCP_SYN, TCP_ACK))
			return
		end
		if band(flags, TCP_ACK) ~= 0 and ack == conn.sndNxt then
			conn.state = "established"
			conn.sndUna = ack
		else
			return
		end
	end
	const finSeq = seqAdd(seq, dataLength)
	if band(flags, TCP_ACK) ~= 0 then
		if seqLess(conn.sndUna, ack) and not seqLess(conn.sndNxt, ack) then
			conn.sndUna = ack
			conn.duplicateAcks = 0
		elseif
			ack == conn.sndUna
			and conn.sendText
			and conn.sndNxt ~= conn.sndUna
			and dataLength == 0
			and band(flags, TCP_FIN) == 0
		then
			const duplicates = (conn.duplicateAcks or 0) + 1
			conn.duplicateAcks = duplicates
			if duplicates == 3 then
				resend(self, conn, srcMac)
			end
		end
		pumpResponse(self, conn, srcMac)
		const allAcked = ack == conn.sndNxt and (conn.finSent or not conn.sendText)
		if conn.state == "fin_wait" and allAcked then
			conn.state = "time_wait"
			conn.sendText = nil
		elseif conn.state == "last_ack" and allAcked then
			conn.state = "closed"
		end
	end
	if dataLength > 0 then
		if seq == conn.rcvNxt then
			conn.rcvNxt = finSeq
			if not conn.httpSent then
				conn.requestText ..= buffer.tostring(data)
			end
			if not processHttp(self, conn, srcMac) then
				sendAck(self, conn, srcMac)
			end
		else
			sendAck(self, conn, srcMac)
		end
	end
	if band(flags, TCP_FIN) ~= 0 then
		if finSeq == conn.rcvNxt then
			conn.rcvNxt = seqAdd(conn.rcvNxt, 1)
			sendAck(self, conn, srcMac)
			if conn.state == "established" then
				sendSegment(self, conn, srcMac, conn.sndNxt, bor(TCP_ACK, TCP_FIN))
				conn.sndNxt = seqAdd(conn.sndNxt, 1)
				conn.state = "last_ack"
			end
		elseif dataLength == 0 then
			sendAck(self, conn, srcMac)
		end
	end
end

local function handleIpv4(self: Isp, frame: buffer)
	if buffer.len(frame) < 34 then
		return
	end
	const offset = 14
	const version = band(buffer.readu8(frame, offset), 0xF0)
	if version ~= 0x40 then
		return
	end
	const headerLength = band(buffer.readu8(frame, offset), 0x0F) * 4
	if headerLength < 20 or 14 + headerLength > buffer.len(frame) then
		return
	end
	if checksum(frame, offset, headerLength) ~= 0 then
		return
	end
	const totalLength = readBE16(frame, offset + 2)
	if totalLength < headerLength or 14 + totalLength > buffer.len(frame) then
		return
	end
	const protocol = buffer.readu8(frame, offset + 9)
	const srcIp = readIp(frame, offset + 12)
	const destIp = readIp(frame, offset + 16)
	const srcMac = readMac(frame, 6)
	const payload = buffer.create(totalLength - headerLength)
	buffer.copy(payload, 0, frame, offset + headerLength, totalLength - headerLength)
	if protocol == IP_ICMP then
		if servesIp(self, destIp) then
			handleIcmp(self, srcMac, srcIp, destIp, payload)
		end
	elseif protocol == IP_UDP then
		if buffer.len(payload) < 8 then
			return
		end
		const srcPort = readBE16(payload, 0)
		const dstPort = readBE16(payload, 2)
		const body = buffer.create(buffer.len(payload) - 8)
		buffer.copy(body, 0, payload, 8, buffer.len(body))
		if dstPort == 67 then
			handleDhcp(self, srcMac, body)
		elseif dstPort == 53 and servesIp(self, destIp) then
			handleDns(self, srcMac, srcIp, destIp, srcPort, body)
		end
	elseif protocol == IP_TCP then
		if servesIp(self, destIp) then
			handleTcp(self, srcMac, srcIp, destIp, payload)
		end
	end
end

function Isp.receive(self: Isp, frame: buffer)
	if buffer.len(frame) < 14 then
		return
	end
	const dest = readMac(frame, 0)
	if not sameMac(dest, self.mac) and not sameMac(dest, broadcastMac()) then
		return
	end
	const etherType = readBE16(frame, 12)
	if etherType == ETH_ARP then
		handleArp(self, frame)
	elseif etherType == ETH_IPV4 then
		handleIpv4(self, frame)
	end
end

return Isp
