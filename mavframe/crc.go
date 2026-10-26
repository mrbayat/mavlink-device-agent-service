package mavframe

// crc16MCRF4XX is the MAVLink X.25 / CRC-16/MCRF4XX accumulator.
// The start byte is not included. After the payload, CRC_EXTRA is fed in
// but never placed on the wire.
func crc16MCRF4XX(data []byte, extra byte) uint16 {
	crc := uint16(0xffff)
	for _, b := range data {
		crc = crcAccumulate(crc, b)
	}
	return crcAccumulate(crc, extra)
}

func crcAccumulate(crc uint16, data byte) uint16 {
	tmp := data ^ byte(crc&0xff)
	tmp ^= tmp << 4
	return crc>>8 ^ uint16(tmp)<<8 ^ uint16(tmp)<<3 ^ uint16(tmp)>>4
}
