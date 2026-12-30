package store

import (
	"sendcopy-backend/internal/config"
)

// RelayUsage is the file traffic of one period in bytes. Reserved bytes belong
// to transfers that the relay has admitted and not passed on yet.
type RelayUsage struct {
	Group, GroupReserved int64
	Total, TotalReserved int64
}

// groupMember is true for the device of parameter 1 and for every device that
// is in a group with it.
func groupMember(column string) string {
	return "(" + column + "=?1 OR " + column + ` IN (SELECT device_id FROM devices WHERE active=1 AND group_id IN
		(SELECT group_id FROM devices WHERE active=1 AND device_id=?1)))`
}

// AddRelayUsage counts bytes that the relay passed on for a sender.
func (d *DB) AddRelayUsage(period, deviceID string, bytes int64) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec(`INSERT INTO relay_usage (period,device_id,bytes) VALUES (?,?,?)
		ON CONFLICT(period,device_id) DO UPDATE SET bytes=bytes+excluded.bytes`, period, deviceID, bytes)
	return err
}

// GetRelayUsage adds up the traffic of a device and of its group. The usage
// belongs to the devices, so a new group does not start from zero.
func (d *DB) GetRelayUsage(period, deviceID string) (RelayUsage, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var u RelayUsage
	err := d.db.QueryRow(`SELECT COALESCE(SUM(bytes),0),
		COALESCE(SUM(CASE WHEN `+groupMember("device_id")+` THEN bytes END),0)
		FROM relay_usage WHERE period=?2`, deviceID, period).Scan(&u.Total, &u.Group)
	if err != nil {
		return u, err
	}
	err = d.db.QueryRow(`SELECT COALESCE(SUM(rest),0), COALESCE(SUM(CASE WHEN `+groupMember("sender_id")+` THEN rest END),0)
		FROM (SELECT sender_id, MAX(file_size-next_chunk*?2,0)+((file_size+?2-1)/?2-next_chunk)*?4 AS rest FROM resumable_transfers
		WHERE admitted=1 AND phase='accepted' AND expires_at>?3)`, deviceID, config.ChunkSize, nowMs(), config.ChunkOverhead).Scan(&u.TotalReserved, &u.GroupReserved)
	return u, err
}

// CleanupRelayUsage forgets the traffic of earlier periods.
func (d *DB) CleanupRelayUsage(period string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec("DELETE FROM relay_usage WHERE period<?", period)
	return err
}
