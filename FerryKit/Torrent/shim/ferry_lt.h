// Flat C surface over libtorrent for Swift. Every call is exception-safe:
// failures return -1 (or NULL) and copy a message into err when it is non-NULL.
#ifndef FERRY_LT_H
#define FERRY_LT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ferry_session ferry_session;

typedef struct {
    char path[1024];        // inside the torrent, folders joined by '/', the torrent's name first
    int64_t size;
    int64_t done;           // bytes of it checked, for a running torrent; 0 from a .torrent file
    int32_t priority;       // 0 skipped, 1 to 7 wanted
} ferry_file;

typedef struct {
    int32_t state;          // lt::torrent_status::state_t
    float progress;         // 0...1
    int64_t total_done;
    int64_t total_wanted;
    int32_t download_rate;  // bytes per second
    int32_t upload_rate;
    int32_t num_peers;
    int32_t is_seeding;
    int32_t is_paused;
    int32_t has_metadata;   // a magnet's file list has arrived from peers
    int64_t total_upload;   // bytes sent to peers, all time
    int32_t is_finished;    // every chosen file arrived and was checked; seeding needs every file
    char error[256];        // empty when the torrent has no error
    char name[512];         // the magnet's dn until metadata arrives, then the torrent's name
    char info_hash[65];     // v1 SHA-1 in hex, or the v2 SHA-256 when there is no v1
} ferry_status;

typedef struct {
    char url[512];
    int32_t tier;           // lower tiers are asked first
    int32_t state;          // 0 not asked yet, 1 answered, 2 not answering, 3 asking now
    int32_t fails;          // failures in a row
    int64_t next_announce;  // seconds until it is asked again; -1 when unknown
    char message[256];      // its last error, or the message it sent; empty when none
} ferry_tracker;

// listen is a libtorrent listen_interfaces string, e.g. "127.0.0.1:0".
// discovery != 0 enables DHT; 0 disables it. LSD, UPnP and NAT-PMP, which reach the local
// network, start off: ferry_session_set_local_discovery turns them on.
ferry_session *ferry_session_create(const char *listen, int discovery, char *err, size_t errlen);
void ferry_session_destroy(ferry_session *s);
int ferry_session_listen_port(ferry_session *s);

// Lets several peers share one address, as every test client on loopback does; for the test
// seeder only, since a client's lingering connection otherwise turns the next one away.
void ferry_session_allow_peers_per_address(ferry_session *s);

// Turns LSD, UPnP and NAT-PMP on or off. iOS asks for Local Network access the first time they
// run, so Ferry turns them on with the first torrent, where the question makes sense.
void ferry_session_set_local_discovery(ferry_session *s, int on);
int ferry_session_local_discovery(ferry_session *s);

// Opens the listen and outgoing sockets again, as after Wi-Fi gave way to cellular: sockets
// bound to an address that went away would otherwise wait for timeouts. Returns 0 or -1.
int ferry_session_reopen_sockets(ferry_session *s);

// Caps the session's upload and download in bytes a second; 0 is no cap. A cap covers peers
// on the local network too, which libtorrent otherwise leaves unlimited.
void ferry_session_set_rate_limits(ferry_session *s, int upload, int download);

// Writes a .torrent for a single file; piece_size 0 lets libtorrent choose.
int ferry_create_torrent(const char *file_path, const char *torrent_out, int piece_size, char *err, size_t errlen);

// Writes a magnet link for a .torrent file into out.
int ferry_make_magnet(const char *torrent_path, char *out, size_t outlen, char *err, size_t errlen);

// Checks a magnet link without a session: v1 (btih), v2 (btmh) or hybrid. Writes its dn
// (empty when it has none) and its info hash in hex. Returns 0, or -1 with a reason.
int ferry_parse_magnet(const char *uri, char *name, size_t namelen, char *hash, size_t hashlen, char *err, size_t errlen);

// Return a torrent id >= 0, or -1.
int ferry_add_torrent_file(ferry_session *s, const char *torrent_path, const char *save_path, char *err, size_t errlen);
int ferry_add_magnet(ferry_session *s, const char *uri, const char *save_path, char *err, size_t errlen);
// Adds a magnet only to fetch its metadata from peers: in upload mode and not auto-managed, so no
// piece is requested and no file is written.
int ferry_add_magnet_metadata_only(ferry_session *s, const char *uri, const char *save_path, char *err, size_t errlen);

// Adds a torrent from resume data a save wrote, trusting its record of finished pieces so
// nothing is checked again. Returns a torrent id >= 0, or -1.
int ferry_add_resume(ferry_session *s, const char *resume_path, const char *save_path, char *err, size_t errlen);

// Saves a torrent's resume data (finished pieces, file list, peers) to path, replacing it
// whole: written beside it, then renamed. Waits up to 10 s for libtorrent. Returns 0 or -1.
int ferry_save_resume(ferry_session *s, int id, const char *path, char *err, size_t errlen);
// Writes a torrent's metadata as a .torrent file, atomically; it must have its metadata.
int ferry_save_torrent(ferry_session *s, int id, const char *path, char *err, size_t errlen);

// The files of a .torrent on disk, or of a running torrent once its file list is known, in the
// torrent's order. Writes up to max into out and returns how many the torrent has, which may be
// more than max; -1 with a reason when there is no file list yet.
int ferry_torrent_file_files(const char *torrent_path, ferry_file *out, int max, char *err, size_t errlen);
int ferry_files(ferry_session *s, int id, ferry_file *out, int max, char *err, size_t errlen);

// One priority a file, in the torrent's order: 0 skips a file, 4 is libtorrent's default.
int ferry_set_file_priorities(ferry_session *s, int id, const uint8_t *priorities, int count, char *err, size_t errlen);

// Adds trackers, one URL a line, in one tier below the torrent's own. Returns 0 or -1.
int ferry_add_trackers(ferry_session *s, int id, const char *urls, int tier, char *err, size_t errlen);
// A torrent's trackers with each one's last result; like ferry_files, returns how many there are.
int ferry_trackers(ferry_session *s, int id, ferry_tracker *out, int max, char *err, size_t errlen);

int ferry_connect_peer(ferry_session *s, int id, const char *ip, int port, char *err, size_t errlen);
int ferry_pause(ferry_session *s, int id);
int ferry_resume(ferry_session *s, int id);
int ferry_remove(ferry_session *s, int id, int delete_files);
int ferry_status_get(ferry_session *s, int id, ferry_status *out);

#ifdef __cplusplus
}
#endif

#endif
