#include <vlc/vlc.h>

static inline const char *lumiere_snapshot_filename(const libvlc_event_t *event)
{
    if (event == NULL || event->type != libvlc_MediaPlayerSnapshotTaken)
        return NULL;
    return event->u.media_player_snapshot_taken.psz_filename;
}
