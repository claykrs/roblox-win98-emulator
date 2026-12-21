# Networking - NE2000 + virtual ISP

## Guest side

- `core/Ne2000.lua`: DP8390-compatible ISA card at `0x300`, IRQ3 (what Windows 98 assigns a detected NE2000; IRQ10/11 carry the PCI PIRQs).
- 32 KiB packet RAM; pages `0x46..0x7F` form the receive ring, with 16-bit
  remote DMA through `0x310`.
- MAC/PAR page, receive/transmit status, interrupt mask/status, ring wrap and
  a host transmit callback.
- Windows 98 has a built-in NE2000 driver; DOS uses a packet driver.
- In word mode (DCR.WTS) an 8-bit access to the data port moves a whole word
  (the low byte is returned or written, the address advances by 2), as on
  the real card. Windows 98's driver reads the station address with six byte
  `IN`s in word mode; before this it saw `52-52-54-54-00-00`.
- Checked in Windows 98: DHCP lease `10.0.2.15` / gateway `10.0.2.2`
  (`winipcfg`), `ping rvpc.local`, and Internet Explorer loading
  `http://rvpc.local/`. IE's first run opens the MSN signup wizard; see
  [WIN98.md](WIN98.md#known-limits) for the registry value that skips it.
- In any TCR loopback mode, transmitted frames go to the receive ring and
  stay off the virtual network. Physical transceiver effects are omitted.
- `tests/Ne2000Tests.lua` covers reset, PAR, remote DMA, TX, loopback, RX headers and IRQs.

## Host side

`core/Isp.lua` is the in-process virtual ISP. It is environment-pure and attaches
to a NE2000:

```lua
const isp = Isp.new()
isp:attach(ne2000)
```

Implemented now:

- Ethernet framing and ARP request/reply.
- IPv4 header/checksum and ICMP echo reply.
- UDP transport helper.
- DHCP DISCOVER/OFFER and REQUEST/ACK for `10.0.2.15`.
- DNS A answers (`rvpc.local` -> `10.0.2.80` by default).
- TCP (handshake, MSS/window segmenting, retransmit, FIN/RST) and a minimal
  HTTP/1.0 server on `10.0.2.80:80`; `Isp:setHttpHandler` serves custom pages.
- NE2000-to-ISP ARP round trip covered by a test.

## Real internet relay

For real HTTP/TCP, run a small relay outside Roblox:

- Roblox server <-> relay over HTTPS/long-poll (no WebSocket/raw TCP in
  `HttpService`).
- Relay opens real sockets and forwards bytes.
- TLS is terminated at the relay; the guest sees plain HTTP where needed.

Never expose Roblox cookies or raw credentials to guest code.
