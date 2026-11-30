#include "ferry_lt.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_class.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <sstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace lt = libtorrent;

struct ferry_session {
    lt::session session;
    std::mutex lock;
    // Held while saving resume data: the save pops the session's alerts, which one caller at
    // a time may do.
    std::mutex alerts;
    // Ids are indices; a removed torrent leaves an invalid handle so ids stay stable.
    std::vector<lt::torrent_handle> torrents;

    explicit ferry_session(lt::settings_pack const &pack) : session(pack) {}
};

namespace {

void set_err(char *err, size_t errlen, char const *msg) {
    if (err == nullptr || errlen == 0) return;
    std::strncpy(err, msg, errlen - 1);
    err[errlen - 1] = '\0';
}

lt::torrent_handle handle_for(ferry_session *s, int id) {
    std::lock_guard<std::mutex> guard(s->lock);
    if (id < 0 || static_cast<size_t>(id) >= s->torrents.size()) return {};
    return s->torrents[static_cast<size_t>(id)];
}

std::string hash_hex(lt::info_hash_t const &hashes) {
    std::ostringstream out;
    if (hashes.has_v1()) {
        out << hashes.v1;
    } else {
        out << hashes.v2;
    }
    return out.str();
}

int write_files(lt::file_storage const &fs, std::vector<std::int64_t> const &done,
                std::vector<lt::download_priority_t> const &priorities, ferry_file *out, int max) {
    int const count = fs.num_files();
    for (int i = 0; i < count && i < max; ++i) {
        lt::file_index_t const index{i};
        out[i] = ferry_file{};
        set_err(out[i].path, sizeof(out[i].path), fs.file_path(index).c_str());
        out[i].size = fs.file_size(index);
        out[i].done = static_cast<size_t>(i) < done.size() ? done[static_cast<size_t>(i)] : 0;
        out[i].priority = static_cast<size_t>(i) < priorities.size()
            ? static_cast<int32_t>(static_cast<std::uint8_t>(priorities[static_cast<size_t>(i)]))
            : 4;
    }
    return count;
}

int add(ferry_session *s, lt::add_torrent_params params) {
    lt::torrent_handle h = s->session.add_torrent(std::move(params));
    std::lock_guard<std::mutex> guard(s->lock);
    s->torrents.push_back(h);
    return static_cast<int>(s->torrents.size() - 1);
}

}  // namespace

extern "C" {

ferry_session *ferry_session_create(const char *listen, int discovery, char *err, size_t errlen) {
    try {
        lt::settings_pack pack;
        pack.set_str(lt::settings_pack::listen_interfaces, listen);
        bool const on = discovery != 0;
        pack.set_bool(lt::settings_pack::enable_dht, on);
        pack.set_bool(lt::settings_pack::enable_lsd, false);
        pack.set_bool(lt::settings_pack::enable_upnp, false);
        pack.set_bool(lt::settings_pack::enable_natpmp, false);
        // iOS gives OpenSSL no root certificates, so checking a tracker's would refuse every
        // HTTPS tracker; unchecked it is no weaker than an HTTP tracker (decision 0004).
        pack.set_bool(lt::settings_pack::validate_https_trackers, false);
        // Storage carries save_resume_data_alert and its failure.
        pack.set_int(lt::settings_pack::alert_mask, lt::alert_category::error | lt::alert_category::storage);
        return new ferry_session(pack);
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return nullptr;
    }
}

void ferry_session_destroy(ferry_session *s) { delete s; }

int ferry_session_listen_port(ferry_session *s) {
    try {
        return s->session.listen_port();
    } catch (...) {
        return -1;
    }
}

void ferry_session_allow_peers_per_address(ferry_session *s) {
    // An exception must not cross into Swift; the seeder then keeps libtorrent's default.
    try {
        lt::settings_pack pack;
        pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
        s->session.apply_settings(std::move(pack));
    } catch (...) {
    }
}

void ferry_session_set_local_discovery(ferry_session *s, int on) {
    // An exception must not cross into Swift; discovery that fails to change stays as it was.
    try {
        lt::settings_pack pack;
        pack.set_bool(lt::settings_pack::enable_lsd, on != 0);
        pack.set_bool(lt::settings_pack::enable_upnp, on != 0);
        pack.set_bool(lt::settings_pack::enable_natpmp, on != 0);
        s->session.apply_settings(std::move(pack));
    } catch (...) {
    }
}

int ferry_session_local_discovery(ferry_session *s) {
    try {
        return s->session.get_settings().get_bool(lt::settings_pack::enable_lsd) ? 1 : 0;
    } catch (...) {
        return -1;
    }
}

int ferry_session_reopen_sockets(ferry_session *s) {
    try {
        s->session.reopen_network_sockets();
        return 0;
    } catch (...) {
        return -1;
    }
}

void ferry_session_set_rate_limits(ferry_session *s, int upload, int download) {
    // An exception must not cross into Swift; a limit that fails to apply keeps the last one.
    try {
    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::upload_rate_limit, upload);
    pack.set_int(lt::settings_pack::download_rate_limit, download);
    s->session.apply_settings(std::move(pack));
    // libtorrent 2 puts local-network peers in their own class, unlimited by default.
    lt::peer_class_info local = s->session.get_peer_class(lt::session::local_peer_class_id);
    local.upload_limit = upload;
    local.download_limit = download;
    s->session.set_peer_class(lt::session::local_peer_class_id, local);
    } catch (...) {
    }
}

int ferry_create_torrent(const char *file_path, const char *torrent_out, int piece_size, char *err, size_t errlen) {
    try {
        std::string const path(file_path);
        lt::file_storage fs;
        lt::add_files(fs, path);
        if (fs.num_files() == 0) {
            set_err(err, errlen, "no files found");
            return -1;
        }
        lt::create_torrent t(fs, piece_size);
        auto const slash = path.find_last_of('/');
        std::string const parent = slash == std::string::npos ? "." : path.substr(0, slash);
        lt::set_piece_hashes(t, parent);
        std::vector<char> buf;
        lt::bencode(std::back_inserter(buf), t.generate());
        std::ofstream out(torrent_out, std::ios::binary);
        out.write(buf.data(), static_cast<std::streamsize>(buf.size()));
        if (!out) {
            set_err(err, errlen, "could not write torrent file");
            return -1;
        }
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_make_magnet(const char *torrent_path, char *out, size_t outlen, char *err, size_t errlen) {
    try {
        lt::torrent_info const info{std::string(torrent_path)};
        set_err(out, outlen, lt::make_magnet_uri(info).c_str());
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_parse_magnet(const char *uri, char *name, size_t namelen, char *hash, size_t hashlen, char *err, size_t errlen) {
    try {
        lt::error_code ec;
        lt::add_torrent_params const p = lt::parse_magnet_uri(uri, ec);
        if (ec) {
            set_err(err, errlen, ec.message().c_str());
            return -1;
        }
        set_err(name, namelen, p.name.c_str());
        set_err(hash, hashlen, hash_hex(p.info_hashes).c_str());
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_add_torrent_file(ferry_session *s, const char *torrent_path, const char *save_path, char *err, size_t errlen) {
    try {
        lt::add_torrent_params p;
        p.ti = std::make_shared<lt::torrent_info>(std::string(torrent_path));
        p.save_path = save_path;
        return add(s, std::move(p));
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_add_magnet(ferry_session *s, const char *uri, const char *save_path, char *err, size_t errlen) {
    try {
        lt::add_torrent_params p = lt::parse_magnet_uri(uri);
        p.save_path = save_path;
        return add(s, std::move(p));
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_add_magnet_metadata_only(ferry_session *s, const char *uri, const char *save_path, char *err, size_t errlen) {
    try {
        lt::add_torrent_params p = lt::parse_magnet_uri(uri);
        p.save_path = save_path;
        p.flags |= lt::torrent_flags::upload_mode;
        // Auto-managed, libtorrent would take it out of upload mode by itself and start downloading.
        // and the default flags add it paused for the auto-manager to start, so it is unpaused here.
        p.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
        return add(s, std::move(p));
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_add_resume(ferry_session *s, const char *resume_path, const char *save_path, char *err, size_t errlen) {
    try {
        std::ifstream in(resume_path, std::ios::binary);
        if (!in) {
            set_err(err, errlen, "could not read resume data");
            return -1;
        }
        std::vector<char> const buf((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        lt::error_code ec;
        lt::add_torrent_params p = lt::read_resume_data(buf, ec);
        if (ec) {
            set_err(err, errlen, ec.message().c_str());
            return -1;
        }
        p.save_path = save_path;
        return add(s, std::move(p));
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

// Asks libtorrent for the torrent's state with its metadata and writes it to path, as resume data
// or as a .torrent, through a temporary file so a reader never sees half of one.
static int save_params(ferry_session *s, int id, const char *path, bool as_torrent, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        std::lock_guard<std::mutex> guard(s->alerts);
        h.save_resume_data(lt::torrent_handle::flush_disk_cache | lt::torrent_handle::save_info_dict);
        auto const deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        while (std::chrono::steady_clock::now() < deadline) {
            if (s->session.wait_for_alert(std::chrono::milliseconds(500)) == nullptr) continue;
            std::vector<lt::alert *> alerts;
            s->session.pop_alerts(&alerts);
            for (lt::alert *a : alerts) {
                if (auto *failed = lt::alert_cast<lt::save_resume_data_failed_alert>(a); failed && failed->handle == h) {
                    set_err(err, errlen, failed->error.message().c_str());
                    return -1;
                }
                auto *saved = lt::alert_cast<lt::save_resume_data_alert>(a);
                if (saved == nullptr || saved->handle != h) continue;
                std::vector<char> buf;
                if (as_torrent) {
                    // A torrent whose metadata alone came from peers holds v2 hash trees only in
                    // part, which libtorrent refuses to write ("a piece layer is invalid"); left
                    // out, they are missing rather than wrong, and peers send them when it runs.
                    lt::add_torrent_params params = saved->params;
                    params.merkle_trees.clear();
                    params.merkle_tree_mask.clear();
                    params.verified_leaf_hashes.clear();
                    lt::bencode(std::back_inserter(buf),
                                lt::write_torrent_file(params, lt::write_flags::allow_missing_piece_layer));
                } else {
                    buf = lt::write_resume_data_buf(saved->params);
                }
                std::string const temp = std::string(path) + ".partial";
                {
                    std::ofstream out(temp, std::ios::binary | std::ios::trunc);
                    out.write(buf.data(), static_cast<std::streamsize>(buf.size()));
                    out.flush();
                    if (!out) {
                        set_err(err, errlen, "could not write resume data");
                        return -1;
                    }
                }
                if (std::rename(temp.c_str(), path) != 0) {
                    set_err(err, errlen, "could not replace resume data");
                    return -1;
                }
                return 0;
            }
        }
        set_err(err, errlen, "libtorrent did not save resume data within 10 s");
        return -1;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_save_resume(ferry_session *s, int id, const char *path, char *err, size_t errlen) {
    return save_params(s, id, path, false, err, errlen);
}

int ferry_save_torrent(ferry_session *s, int id, const char *path, char *err, size_t errlen) {
    return save_params(s, id, path, true, err, errlen);
}

int ferry_torrent_file_files(const char *torrent_path, ferry_file *out, int max, char *err, size_t errlen) {
    try {
        lt::torrent_info const info{std::string(torrent_path)};
        return write_files(info.files(), {}, {}, out, max);
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_files(ferry_session *s, int id, ferry_file *out, int max, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        std::shared_ptr<lt::torrent_info const> const info = h.torrent_file();
        if (!info) {
            set_err(err, errlen, "the file list has not arrived yet");
            return -1;
        }
        return write_files(info->files(), h.file_progress(lt::torrent_handle::piece_granularity),
                           h.get_file_priorities(), out, max);
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_set_file_priorities(ferry_session *s, int id, const uint8_t *priorities, int count, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        std::vector<lt::download_priority_t> wanted;
        wanted.reserve(static_cast<size_t>(count));
        for (int i = 0; i < count; ++i) wanted.emplace_back(priorities[i]);
        h.prioritize_files(wanted);
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_add_trackers(ferry_session *s, int id, const char *urls, int tier, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        std::istringstream lines{std::string(urls)};
        std::string url;
        while (std::getline(lines, url)) {
            if (url.empty()) continue;
            lt::announce_entry entry(url);
            entry.tier = static_cast<std::uint8_t>(tier);
            h.add_tracker(entry);
        }
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_trackers(ferry_session *s, int id, ferry_tracker *out, int max, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        std::vector<lt::announce_entry> const trackers = h.trackers();
        auto const now = lt::clock_type::now();
        int const count = static_cast<int>(trackers.size());
        for (int i = 0; i < count && i < max; ++i) {
            lt::announce_entry const &t = trackers[static_cast<size_t>(i)];
            ferry_tracker &o = out[i];
            o = ferry_tracker{};
            set_err(o.url, sizeof(o.url), t.url.c_str());
            o.tier = t.tier;
            o.next_announce = -1;
            bool answered = false, failing = false, asking = false;
            std::string message;
            // A tracker answers per local address and per protocol version; any answer counts.
            for (lt::announce_endpoint const &endpoint : t.endpoints) {
                for (lt::announce_infohash const &ih : endpoint.info_hashes) {
                    asking = asking || ih.updating;
                    if (ih.fails > 0) {
                        failing = true;
                        o.fails = std::max<int32_t>(o.fails, ih.fails);
                        if (ih.last_error) message = ih.last_error.message();
                    } else if (ih.start_sent) {
                        answered = true;
                        if (!ih.message.empty()) message = ih.message;
                    }
                    if (ih.next_announce > now) {
                        auto const left = std::chrono::duration_cast<std::chrono::seconds>(ih.next_announce - now).count();
                        if (o.next_announce < 0 || left < o.next_announce) o.next_announce = left;
                    }
                }
            }
            o.state = answered ? 1 : failing ? 2 : asking ? 3 : 0;
            set_err(o.message, sizeof(o.message), message.c_str());
        }
        return count;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_connect_peer(ferry_session *s, int id, const char *ip, int port, char *err, size_t errlen) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) {
            set_err(err, errlen, "unknown torrent id");
            return -1;
        }
        h.connect_peer(lt::tcp::endpoint(lt::make_address(ip), static_cast<unsigned short>(port)));
        return 0;
    } catch (std::exception const &e) {
        set_err(err, errlen, e.what());
        return -1;
    }
}

int ferry_pause(ferry_session *s, int id) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) return -1;
        h.unset_flags(lt::torrent_flags::auto_managed);
        h.pause();
        return 0;
    } catch (...) {
        return -1;
    }
}

int ferry_resume(ferry_session *s, int id) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) return -1;
        h.resume();
        return 0;
    } catch (...) {
        return -1;
    }
}

int ferry_remove(ferry_session *s, int id, int delete_files) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) return -1;
        s->session.remove_torrent(h, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
        std::lock_guard<std::mutex> guard(s->lock);
        s->torrents[static_cast<size_t>(id)] = lt::torrent_handle{};
        return 0;
    } catch (...) {
        return -1;
    }
}

int ferry_status_get(ferry_session *s, int id, ferry_status *out) {
    try {
        lt::torrent_handle h = handle_for(s, id);
        if (!h.is_valid()) return -1;
        lt::torrent_status const st = h.status();
        *out = ferry_status{};
        out->state = static_cast<int32_t>(st.state);
        out->progress = st.progress;
        out->total_done = st.total_done;
        out->total_wanted = st.total_wanted;
        out->download_rate = st.download_rate;
        out->upload_rate = st.upload_rate;
        out->num_peers = st.num_peers;
        out->is_seeding = st.is_seeding ? 1 : 0;
        out->is_finished = st.is_finished ? 1 : 0;
        out->is_paused = (st.flags & lt::torrent_flags::paused) ? 1 : 0;
        out->has_metadata = st.has_metadata ? 1 : 0;
        out->total_upload = st.all_time_upload;
        if (st.errc) set_err(out->error, sizeof(out->error), st.errc.message().c_str());
        set_err(out->name, sizeof(out->name), st.name.c_str());
        set_err(out->info_hash, sizeof(out->info_hash), hash_hex(st.info_hashes).c_str());
        return 0;
    } catch (...) {
        return -1;
    }
}

}  // extern "C"
