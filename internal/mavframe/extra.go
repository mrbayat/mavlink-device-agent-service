package mavframe

// HeartbeatMsgID is MAVLink HEARTBEAT.
const HeartbeatMsgID uint32 = 0

// HeartbeatCRCExtra is the official CRC_EXTRA for HEARTBEAT.
const HeartbeatCRCExtra byte = 50

// CRCExtra looks up the dialect CRC_EXTRA byte for a message ID.
// A missing ID is treated like a bad CRC: the candidate is dropped
// and the reader advances one byte.
type CRCExtra interface {
	Extra(msgID uint32) (extra byte, ok bool)
}

// Table is an injectable CRC_EXTRA map.
type Table map[uint32]byte

// Extra implements CRCExtra.
func (t Table) Extra(msgID uint32) (byte, bool) {
	v, ok := t[msgID]
	return v, ok
}

func lookupExtra(extra CRCExtra, msgID uint32) (byte, bool) {
	if extra == nil {
		return 0, false
	}
	return extra.Extra(msgID)
}
