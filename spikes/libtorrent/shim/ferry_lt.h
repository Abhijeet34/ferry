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
    int32_t state;          // lt::torrent_status::state_t
    float progress;         // 0...1
    int64_t total_done;
    int64_t total_wanted;
    int32_t download_rate;  // bytes per second
    int32_t upload_rate;
    int32_t num_peers;
    int32_t is_seeding;
    int32_t is_paused;
    char error[256];        // empty when the torrent has no error
} ferry_status;

// listen is a libtorrent listen_interfaces string, e.g. "127.0.0.1:0".
// discovery != 0 enables DHT, LSD, UPnP and NAT-PMP; 0 disables all four.
ferry_session *ferry_session_create(const char *listen, int discovery, char *err, size_t errlen);
void ferry_session_destroy(ferry_session *s);
int ferry_session_listen_port(ferry_session *s);

// Writes a .torrent for a single file; piece_size 0 lets libtorrent choose.
int ferry_create_torrent(const char *file_path, const char *torrent_out, int piece_size, char *err, size_t errlen);

// Return a torrent id >= 0, or -1.
int ferry_add_torrent_file(ferry_session *s, const char *torrent_path, const char *save_path, char *err, size_t errlen);
int ferry_add_magnet(ferry_session *s, const char *uri, const char *save_path, char *err, size_t errlen);

int ferry_connect_peer(ferry_session *s, int id, const char *ip, int port, char *err, size_t errlen);
int ferry_pause(ferry_session *s, int id);
int ferry_resume(ferry_session *s, int id);
int ferry_remove(ferry_session *s, int id, int delete_files);
int ferry_status_get(ferry_session *s, int id, ferry_status *out);

#ifdef __cplusplus
}
#endif

#endif
