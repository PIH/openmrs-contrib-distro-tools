# Which Percona XtraBackup a MySQL version takes: for backup-percona, convert-percona-backup and
# the MySQL toolkit's percona-restore-check.sh (which runs it with plain sh). Sourced after images.sh, or with its
# PERCONA_IMAGE* variables set.
#
# XtraBackup follows MySQL's versions, and neither of these reads the other's data directories:
# 2.4 (PERCONA_IMAGE, innobackupex) for 5.6, and 8.4 (PERCONA_IMAGE_84, xtrabackup) for 8.4.
# Both keep a backup's MySQL version in its xtrabackup_info (server_version = 8.4.13).

# The major version (5.6, 8.4) of a server version such as 5.6.51-log or 8.4.13.
mysql_major() { # <version>
    echo "$1" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p'
}

# Prints the XtraBackup image for MySQL <version>; returns 1 for one neither takes (8.0, 9.x). Below
# 8, it's 2.4, as it was for every server before 8.4 came.
percona_image_for() { # <version>
    case "$1" in
        8.4.*) echo "$PERCONA_IMAGE_84" ;;
        8.*|9.*) return 1 ;;
        *) echo "$PERCONA_IMAGE" ;;
    esac
}
