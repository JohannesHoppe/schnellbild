// UnRAR's license (Vendor/unrar/license.txt, Resources/Licenses/UnRAR-license.txt),
// paragraph 2:
//   UnRAR source code may be used in any software to handle
//   RAR archives without limitations free of charge, but cannot be
//   used to develop RAR (WinRAR) compatible archiver and to
//   re-create RAR compression algorithm, which is proprietary.
//   Distribution of modified UnRAR source code in separate form
//   or as a part of other software is permitted, provided that
//   full text of this paragraph, starting from "UnRAR source code"
//   words, is included in license, or in documentation if license
//   is not available, and in source code comments of resulting package.
//
// A small C face for UnRAR's DLL interface (unrar/dll.hpp): UTF-8 names,
// data through a callback, passwords and volumes answered here.
//
// UnRAR keeps its error state (ErrHandler) per thread here (fetch_unrar.sh
// makes it thread_local) and returns it after every header and every file:
// a warning from an earlier archive on the same thread (an unfinished
// download) would make the next call fail, so the state is cleared before
// each call. A handle also keeps the code of the last file it processed
// and returns it with the next header: a header read whole (it has a name)
// that comes with exactly that code counts as read, except a password
// error where the headers themselves are encrypted; any other code (a
// damaged header) stands. A file's
// data is checked against its CRC32 here where it has one.
#include <wchar.h>
#include <string.h>
#include <sys/stat.h>
#include <string>
#include <exception>
#include <memory>
#include <new>
#include <algorithm>
#include <vector>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include "unrar/rar.hpp"
#include "include/CArchives.h"


// UnRAR's handle, declared as in dll.cpp (fetch_unrar.sh checks that
// declaration is unchanged): the current file's header holds whether RAR5
// stored a password check value for it, which the DLL's header doesn't say
struct DataSet
{
  CommandData Cmd;
  Archive Arc;
  CmdExtract Extract;
  int OpenMode;
  int HeaderSize;

  DataSet():Arc(&Cmd),Extract(&Cmd) {};
};

// UnRAR throws its RAR_EXIT where a file fails (Tell and Seek on one
// closed: a share gone, the archive removed while a volume is missing), and
// its DLL functions don't catch every exception memory running short makes.
// None may cross into Swift, which would end the app: every call into
// UnRAR runs in here and becomes an error code
template <class Call> static int guarded(Call call) {
    try { return call(); }
    catch (RAR_EXIT) { return ERAR_EREAD; }
    catch (const std::exception &) { return ERAR_NO_MEMORY; }
    catch (...) { return ERAR_UNKNOWN; }
}

// Whether something other than a regular file lies where UnRAR looks for
// the volume after `arc`'s: opening a FIFO would wait for its writer for
// ever. The names are UnRAR's own (MergeArchive in volume.cpp: by the
// archive's numbering, then by the old one)
static bool nextVolumeRefused(const Archive &arc) {
    for (bool oldNumbering : {!arc.NewNumbering, true}) {
        std::wstring name = arc.FileName;
        NextVolumeName(name, oldNumbering);
        uint mode = GetFileAttr(name);   // 0: nothing there
        if (mode != 0 && !S_ISREG(mode)) return true;
    }
    return false;
}

// A running CRC32 over a file's data, through UnRAR's own (fast) CRC32,
// which leaves the start and end inversion to its caller
static uint32_t crc32Update(uint32_t crc, const uint8_t *bytes, size_t count) {
    return ~CRC32(~crc, bytes, count);
}

// The files UnRAR has open in a source (SBRarSource), each with its position.
// A file's handle holds its place here in the upper half and -1 in the lower:
// no descriptor of the system, whichever way UnRAR passes it on.
struct SourceFiles {
    SBRarSource source{};
    struct Open { int file; int64_t position; int64_t size; };
    std::vector<Open> files;

    static off_t handle(size_t place) { return ((off_t)(place + 1) << 32) | 0xFFFFFFFF; }
    Open *at(off_t handle) {
        size_t place = (size_t)(handle >> 32);
        if (place == 0 || place > files.size() || files[place - 1].file < 0) return nullptr;
        return &files[place - 1];
    }
};

// The source of the archive this thread's call into UnRAR is for; none: files on disk
static thread_local SourceFiles *currentSource = nullptr;

struct InSource {
    SourceFiles *before = currentSource;
    explicit InSource(SourceFiles *files) { currentSource = files && files->source.read ? files : nullptr; }
    ~InSource() { currentSource = before; }
};

// UnRAR's file access (file.cpp, by fetch_unrar.sh's patch)
off_t sb_file_open(const char *name, int flags) {
    SourceFiles *in = currentSource;
    if (!in) return open(name, flags);
    int file = in->source.open(in->source.context, name);
    if (file < 0) { errno = ENOENT; return -1; }
    in->files.push_back({file, 0, in->source.size(in->source.context, file)});
    return SourceFiles::handle(in->files.size() - 1);
}

ssize_t sb_file_read(off_t file, void *data, size_t size) {
    if (!currentSource) return read((int)file, data, size);
    SourceFiles::Open *open = currentSource->at(file);
    if (!open) { errno = EBADF; return -1; }
    // Whole, as a file on disk is read: less only at the end
    size_t total = 0;
    while (total < size) {
        ssize_t got = currentSource->source.read(currentSource->source.context, open->file, open->position, (char *)data + total, size - total);
        if (got < 0) { errno = EIO; return -1; }
        if (got == 0) break;
        total += (size_t)got;
        open->position += got;
    }
    return (ssize_t)total;
}

off_t sb_file_seek(off_t file, off_t offset, int method) {
    if (!currentSource) return lseek((int)file, offset, method);
    SourceFiles::Open *open = currentSource->at(file);
    if (!open) { errno = EBADF; return -1; }
    int64_t from = method == SEEK_SET ? 0 : method == SEEK_CUR ? open->position : open->size, to;
    if (__builtin_add_overflow(from, (int64_t)offset, &to) || to < 0) { errno = EINVAL; return -1; }
    open->position = to;
    return to;
}

int sb_file_close(off_t file) {
    if (!currentSource) return close((int)file);
    SourceFiles::Open *open = currentSource->at(file);
    if (!open) { errno = EBADF; return -1; }
    currentSource->source.close(currentSource->source.context, open->file);
    open->file = -1;
    return 0;
}

struct SBRar {
    HANDLE handle = nullptr;
    SourceFiles files;
    std::wstring password;
    bool hasPassword = false;
    bool passwordAsked = false;
    bool volumeMissing = false;
    // Ended where a header was due past the file's end: cut short
    bool cutShort = false;
    bool headersEncrypted = false;
    bool solid = false;
    bool volume = false;
    SBRarData data = nullptr;
    void *context = nullptr;
    bool stopped = false;
    // What the last RARProcessFile returned: UnRAR hands it back with the
    // next header
    int lastProcessed = ERAR_SUCCESS;
    // The current entry, for checking its data
    uint32_t expectedCRC = 0;
    bool checkCRC = false;
    uint64_t expectedSize = 0;
    bool encrypted = false;
    uint32_t crc = 0;
    uint64_t received = 0;
    // The current entry's whole name: UnRAR's header struct holds only
    // its first 1023 characters, its FileNameEx all of it (up to
    // MAXPATHSIZE)
    std::wstring nameW = std::wstring(MAXPATHSIZE, L'\0');
    std::string name;
};

// UTF-8 ⇄ the wide strings UnRAR takes, with UnRAR's own converters
static std::wstring fromUTF8(const char *s) {
    std::wstring out;
    UtfToWide(s, out);
    return out;
}

static void toUTF8(const wchar_t *w, char *out, size_t size) {
    WideToUtf(w, out, size);
}

static int CALLBACK callback(UINT message, LPARAM user, LPARAM p1, LPARAM p2) {
    SBRar *rar = (SBRar *)user;
    switch (message) {
    case UCM_CHANGEVOLUMEW:
    case UCM_CHANGEVOLUME:
        // Asked for a volume that isn't there: stop with what was read.
        if (p2 == RAR_VOL_ASK) { rar->volumeMissing = true; return -1; }
        // A volume was opened: the one after it is looked at before UnRAR
        // opens that, and counts as missing when it may not be opened
        if (message == UCM_CHANGEVOLUMEW && nextVolumeRefused(((DataSet *)rar->handle)->Arc)) { rar->volumeMissing = true; return -1; }
        return 1;
    case UCM_PROCESSDATA:
        if (!rar->data) return 1;
        rar->crc = crc32Update(rar->crc, (const uint8_t *)p1, (size_t)p2);
        rar->received += (uint64_t)p2;
        if (rar->data(rar->context, (const uint8_t *)p1, (size_t)p2)) return 1;
        rar->stopped = true;
        return -1;
    case UCM_NEEDPASSWORDW:
        rar->passwordAsked = true;
        if (!rar->hasPassword || p2 <= 0) return -1;
        wcsncpy((wchar_t *)p1, rar->password.c_str(), (size_t)p2 - 1);
        ((wchar_t *)p1)[p2 - 1] = 0;
        return 1;
    case UCM_NEEDPASSWORD:
        return -1;   // the wide version above answers
    default:
        return 0;
    }
}

// Closes an archive that isn't handed out, also when an exception ends its opening
struct CloseRar {
    void operator()(SBRar *rar) const {
        InSource in(&rar->files);
        if (rar->handle) RARCloseArchive(rar->handle);
        delete rar;
    }
};

static SBRar *openArchive(const char *path, const char *password, int list_only, const SBRarSource *source,
                          int *result, int *password_asked) {
    std::unique_ptr<SBRar, CloseRar> rar(new (std::nothrow) SBRar());
    if (!rar) { *result = ERAR_NO_MEMORY; return nullptr; }
    if (source) rar->files.source = *source;
    if (password) { rar->password = fromUTF8(password); rar->hasPassword = true; }
    std::wstring widePath = fromUTF8(path);
    RAROpenArchiveDataEx data;
    memset(&data, 0, sizeof(data));
    data.ArcNameW = (wchar_t *)widePath.c_str();
    // RAR_OM_LIST would skip the headers of files continued from an
    // earlier volume by calling itself once per header (a crafted archive
    // of many such headers overflows the stack); the caller skips them
    data.OpenMode = list_only ? RAR_OM_LIST_INCSPLIT : RAR_OM_EXTRACT;
    data.Callback = callback;
    data.UserData = (LPARAM)rar.get();
    InSource in(&rar->files);
    {
        ErrHandler.Clean();
        rar->handle = RAROpenArchiveEx(&data);
    }
    *result = (int)data.OpenResult;
    *password_asked = rar->passwordAsked;
    if (!rar->handle || data.OpenResult != ERAR_SUCCESS) return nullptr;
    rar->headersEncrypted = (data.Flags & ROADF_ENCHEADERS) != 0;
    rar->solid = (data.Flags & ROADF_SOLID) != 0;
    rar->volume = (data.Flags & ROADF_VOLUME) != 0;
    if (rar->volume && nextVolumeRefused(((DataSet *)rar->handle)->Arc)) {
        *result = ERAR_EOPEN;
        return nullptr;
    }
    return rar.release();
}

extern "C" SBRar *sb_rar_open(const char *path, const char *password, int list_only,
                              const SBRarSource *source, int *result, int *password_asked) {
    SBRar *rar = nullptr;
    int failure = guarded([&] {
        rar = openArchive(path, password, list_only, source, result, password_asked);
        return ERAR_SUCCESS;
    });
    if (failure != ERAR_SUCCESS) *result = failure;
    return rar;
}

// Whether a RAR 1.5 to 4 archive (headers not encrypted) ends where UnRAR
// stopped reading headers: at the file's end, or before nothing but zero
// bytes padding it to a block, as a copy to some media leaves: at most
// 64 KB of them, the file ending on a 512-byte boundary. More zeros, or a
// file ending elsewhere, are a download still being written into a file
// made at its full size. A header there that runs past the end, the next
// one due past it or any other bytes left are not an end
static bool rar15EndsAt(Archive &arc) {
    int64 at = arc.CurBlockPos, length = arc.FileLength();
    if (at > length || length - at > (1 << 16) || (at < length && length % 512 != 0)) return false;
    int64 saved = arc.File::Tell();
    arc.File::Seek(at, SEEK_SET);
    uint8_t chunk[4096];
    bool zeros = true;
    for (int64 left = length - at; left > 0 && zeros;) {
        int got = arc.File::DirectRead(chunk, (size_t)std::min<int64>(left, sizeof(chunk)));
        if (got <= 0) { zeros = false; break; }
        for (int i = 0; i < got; i++) if (chunk[i] != 0) { zeros = false; break; }
        left -= got;
    }
    arc.File::Seek(saved, SEEK_SET);
    return zeros;
}

static int readNext(SBRar *rar, SBRarEntry *entry) {
    std::unique_ptr<RARHeaderDataEx> header(new (std::nothrow) RARHeaderDataEx());
    if (!header) return ERAR_NO_MEMORY;
    memset(header.get(), 0, sizeof(*header));
    header->RedirName = entry->redirect;
    header->RedirNameSize = sizeof(entry->redirect) / sizeof(wchar_t);
    entry->redirect[0] = 0;
    rar->nameW[0] = 0;
    header->FileNameEx = &rar->nameW[0];
    header->FileNameExSize = (unsigned int)rar->nameW.size();
    rar->name.clear();
    int r;
    {
        ErrHandler.Clean();
        r = RARReadHeaderEx(rar->handle, header.get());
    }
    // The last file's code, handed back with this header (see the top)
    // UnRAR ends a file cut short (a download stopped under its final
    // name) as it ends a whole one. A whole one ends with its end header
    // (RAR5 always writes one); a RAR 1.5 to 4 archive may have none and
    // then ends at the file's end, or before zero bytes padding it, which
    // UnRAR reads as a broken header. A cut one ends inside a header, or
    // where the next header would lie past the file's end
    {
        Archive &arc = ((DataSet *)rar->handle)->Arc;
        bool old = arc.Format != RARFMT50 && arc.GetHeaderType() != HEAD_ENDARC;
        bool padded = old && !arc.Encrypted && rar15EndsAt(arc);
        if (r == ERAR_BAD_DATA && padded) r = ERAR_END_ARCHIVE;
        else if (r == ERAR_END_ARCHIVE && arc.GetHeaderType() != HEAD_ENDARC
                 && !(old && (arc.CurBlockPos == arc.FileLength() || padded))) rar->cutShort = true;
    }
    bool passwordError = r == ERAR_BAD_PASSWORD || r == ERAR_MISSING_PASSWORD;
    if (r != ERAR_SUCCESS && r != ERAR_END_ARCHIVE && header->FileNameW[0] != 0
        && r == rar->lastProcessed && !(passwordError && rar->headersEncrypted)) r = ERAR_SUCCESS;
    if (r == ERAR_SUCCESS) {
        rar->name.clear();
        WideToUtf(std::wstring(rar->nameW.c_str()), rar->name);
        entry->size = ((uint64_t)header->UnpSizeHigh << 32) | header->UnpSize;
        uint64_t filetime = ((uint64_t)header->MtimeHigh << 32) | header->MtimeLow;   // 100 ns since 1601
        entry->modified = filetime ? (int64_t)(filetime / 10000000ULL) - 11644473600LL : 0;
        entry->is_directory = (header->Flags & RHDF_DIRECTORY) != 0;
        entry->is_encrypted = (header->Flags & RHDF_ENCRYPTED) != 0;
        entry->split_before = (header->Flags & RHDF_SPLITBEFORE) != 0;
        entry->split_after = (header->Flags & RHDF_SPLITAFTER) != 0;
        // Hard links and file copies are files whose data is another
        // entry's: kept, with that entry's name; links to outside are not
        entry->redirect_type = (int)header->RedirType;
        if (header->RedirType != FSREDIR_HARDLINK && header->RedirType != FSREDIR_FILECOPY) entry->redirect[0] = 0;
        // RAR5 checks the password against the header's check value before
        // unpacking (extract.cpp): a wrong one fails with no data, so the
        // first bytes that come out show it was right. RAR4 and RAR5
        // without that value show it only by the checksum at the end.
        const Archive &arc = ((DataSet *)rar->handle)->Arc;
        entry->password_checked = entry->is_encrypted && arc.Format == RARFMT50
            && arc.FileHead.UsePswCheck && !arc.BrokenHeader;
        // The CRC of unencrypted, unsplit files (encrypted RAR5 keeps a
        // keyed one; a split file's covers only its part)
        rar->checkCRC = header->HashType == RAR_HASH_CRC32 && !entry->is_encrypted
            && !entry->split_before && !entry->split_after;
        rar->expectedCRC = header->FileCRC;
        rar->expectedSize = entry->size;
        rar->encrypted = entry->is_encrypted;
    }
    return r;
}

extern "C" int sb_rar_next(SBRar *rar, SBRarEntry *entry) {
    InSource in(&rar->files);
    return guarded([&] { return readNext(rar, entry); });
}

extern "C" int sb_rar_read(SBRar *rar, SBRarData data, void *context) {
    rar->data = data;
    rar->context = context;
    rar->stopped = false;
    rar->crc = 0;
    rar->received = 0;
    ErrHandler.Clean();
    InSource in(&rar->files);
    int r = guarded([&] { return RARProcessFile(rar->handle, RAR_TEST, nullptr, nullptr); });
    rar->lastProcessed = r;
    rar->data = nullptr;
    rar->context = nullptr;
    if (rar->stopped) return ERAR_SUCCESS;
    if (rar->volumeMissing) return ERAR_EOPEN;
    if ((r == ERAR_MISSING_PASSWORD || r == ERAR_BAD_PASSWORD) && rar->encrypted) return r;
    // The size UnRAR reports for a file stored from a stream is a placeholder
    bool sizeKnown = rar->expectedSize != (uint64_t)INT64NDF;
    bool whole = !sizeKnown || rar->received == rar->expectedSize;
    // The data itself says whether it came out whole. RAR 1.4 keeps a
    // 16-bit checksum that the DLL reports as CRC32: there UnRAR's own
    // check (a success no other thread can fake) decides.
    if (rar->checkCRC) {
        if (whole && rar->crc == rar->expectedCRC) return ERAR_SUCCESS;
        return whole && r == ERAR_SUCCESS ? ERAR_SUCCESS : ERAR_BAD_DATA;
    }
    if (r == ERAR_UNKNOWN && whole) return ERAR_SUCCESS;
    // Less data than the file holds is no success (a wrong password can
    // end a read early without an error)
    if (r == ERAR_SUCCESS && !whole) return ERAR_BAD_DATA;
    return r;
}

extern "C" int sb_rar_skip(SBRar *rar) {
    ErrHandler.Clean();
    InSource in(&rar->files);
    rar->lastProcessed = guarded([&] { return RARProcessFile(rar->handle, RAR_SKIP, nullptr, nullptr); });
    // Only a missing volume ends it here; anything else shows at the next header
    return rar->volumeMissing ? ERAR_EOPEN : ERAR_SUCCESS;
}

extern "C" int sb_rar_volume_missing(const SBRar *rar) { return rar->volumeMissing; }
extern "C" int sb_rar_cut_short(const SBRar *rar) { return rar->cutShort; }
extern "C" int sb_rar_password_asked(const SBRar *rar) { return rar->passwordAsked; }
extern "C" int sb_rar_headers_encrypted(const SBRar *rar) { return rar->headersEncrypted; }
extern "C" int sb_rar_solid(const SBRar *rar) { return rar->solid; }
extern "C" int sb_rar_volume(const SBRar *rar) { return rar->volume; }

extern "C" const char *sb_rar_name(const SBRar *rar) {
    return rar->name.c_str();
}

extern "C" void sb_rar_redirect_utf8(const SBRarEntry *entry, char *out, size_t size) {
    toUTF8(entry->redirect, out, size);
}

extern "C" void sb_rar_close(SBRar *rar) {
    if (!rar) return;
    InSource in(&rar->files);
    if (rar->handle) guarded([&] { return RARCloseArchive(rar->handle); });
    delete rar;
}
