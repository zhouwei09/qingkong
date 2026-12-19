package main

import "encoding/binary"

// avccPayloader packetizes length-prefixed AVCC/HVCC frames (4-byte big-endian NAL length)
// directly into RFC 6184 (H.264) or RFC 7798 (H.265) RTP payloads without scanning for
// Annex-B start codes and with a single contiguous slab allocation per frame to minimize GC.
type avccPayloader struct {
	hevc bool
}

func (p *avccPayloader) Payload(mtu uint16, payload []byte) [][]byte {
	if len(payload) < 5 || mtu < 16 {
		return nil
	}
	maxPayload := int(mtu)

	// Pass 1: validate NAL lengths and calculate exact total output packets & slab bytes.
	totalPkts := 0
	totalBytes := 0
	for off := 0; off+4 <= len(payload); {
		n := int(binary.BigEndian.Uint32(payload[off : off+4]))
		off += 4
		if n <= 0 || off+n > len(payload) {
			break
		}
		nal := payload[off : off+n]
		off += n
		if p.hevc {
			if n < 2 {
				continue
			}
			nalType := (nal[0] >> 1) & 0x3F
			if nalType == 35 || nalType == 38 { // AUD / FD
				continue
			}
			if n <= maxPayload {
				totalPkts++
				totalBytes += n
			} else {
				body := n - 2
				maxFrag := maxPayload - 3
				if maxFrag <= 0 {
					continue
				}
				frags := (body + maxFrag - 1) / maxFrag
				totalPkts += frags
				totalBytes += body + frags*3
			}
		} else {
			nalType := nal[0] & 0x1F
			if nalType == 9 || nalType == 12 { // AUD / Filler
				continue
			}
			if n <= maxPayload {
				totalPkts++
				totalBytes += n
			} else {
				body := n - 1
				maxFrag := maxPayload - 2
				if maxFrag <= 0 {
					continue
				}
				frags := (body + maxFrag - 1) / maxFrag
				totalPkts += frags
				totalBytes += body + frags*2
			}
		}
	}
	if totalPkts == 0 {
		return nil
	}

	// Pass 2: single contiguous backing slab + single packet slice header (2 allocations per frame).
	slab := make([]byte, totalBytes)
	out := make([][]byte, 0, totalPkts)
	cursor := 0

	for off := 0; off+4 <= len(payload); {
		n := int(binary.BigEndian.Uint32(payload[off : off+4]))
		off += 4
		if n <= 0 || off+n > len(payload) {
			break
		}
		nal := payload[off : off+n]
		off += n

		if p.hevc {
			if n < 2 {
				continue
			}
			nalType := (nal[0] >> 1) & 0x3F
			if nalType == 35 || nalType == 38 {
				continue
			}
			if n <= maxPayload {
				dst := slab[cursor : cursor+n]
				copy(dst, nal)
				out = append(out, dst)
				cursor += n
				continue
			}
			// RFC 7798 Section 4.4.3 Fragmentation Unit (FU, type 49).
			// PayloadHdr: F(1) | Type=49(6) | LayerId(6) | TID(3)
			hdr0 := (nal[0] & 0x81) | (49 << 1)
			hdr1 := nal[1]
			maxFrag := maxPayload - 3
			body := nal[2:]
			for pos := 0; pos < len(body); {
				end := pos + maxFrag
				if end > len(body) {
					end = len(body)
				}
				chunkLen := end - pos
				dst := slab[cursor : cursor+3+chunkLen]
				dst[0] = hdr0
				dst[1] = hdr1
				fuHdr := nalType
				if pos == 0 {
					fuHdr |= 0x80 // S bit
				}
				if end == len(body) {
					fuHdr |= 0x40 // E bit
				}
				dst[2] = fuHdr
				copy(dst[3:], body[pos:end])
				out = append(out, dst)
				cursor += 3 + chunkLen
				pos = end
			}
		} else {
			nalType := nal[0] & 0x1F
			if nalType == 9 || nalType == 12 {
				continue
			}
			if n <= maxPayload {
				dst := slab[cursor : cursor+n]
				copy(dst, nal)
				out = append(out, dst)
				cursor += n
				continue
			}
			// RFC 6184 Section 5.8 Fragmentation Unit (FU-A, type 28).
			fuIndicator := (nal[0] & 0xE0) | 28
			maxFrag := maxPayload - 2
			body := nal[1:]
			for pos := 0; pos < len(body); {
				end := pos + maxFrag
				if end > len(body) {
					end = len(body)
				}
				chunkLen := end - pos
				dst := slab[cursor : cursor+2+chunkLen]
				dst[0] = fuIndicator
				fuHdr := nalType
				if pos == 0 {
					fuHdr |= 0x80 // S bit
				}
				if end == len(body) {
					fuHdr |= 0x40 // E bit
				}
				dst[1] = fuHdr
				copy(dst[2:], body[pos:end])
				out = append(out, dst)
				cursor += 2 + chunkLen
				pos = end
			}
		}
	}
	return out
}
