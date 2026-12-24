#!/bin/bash
# The web chat draws Markdown with RichText and changes of files with DiffView. This script copies the web version of both
# from their repositories into web/richtext and web/diffview, so that a page needs no package manager and no import map.
#
# Usage: Scripts/sync-web-components.sh [--check] [--richtext DIR] [--diffview DIR]
#   --check          change nothing; name each file that is not as in its repository, and exit with 1 if there is one
#   --richtext DIR   the checkout of github.com/abra-code/RichText; default: RichText beside this repository
#   --diffview DIR   the checkout of github.com/abra-code/DiffView; default: DiffView beside this repository
#
# A copy is the same to the last byte, in the same folders. Beside the copies are the LICENSE of their repository and a
# README.md that says where they come from. Never edit a copy: change the file in its repository and run this again. A file
# that its repository no longer has is removed here.
# Exit status: 0 all is current, 1 --check found a difference, 2 the script could not do its work.

fail() {
    printf 'error: %s\n' "$1" >&2
    if [ -n "$expected" ]; then
        /bin/rm -rf "$expected"
    fi
    exit 2
}

# Fills the folder $expected/<component> with what web/<component> has to be.
collect() {
    local component="$1" name="$2" checkout="$3"
    local source="$checkout/web/$component/src"
    if [ ! -d "$source" ]; then
        fail "$checkout is no checkout of $name with web/$component/src; give its folder with --$component"
    fi
    if [ ! -f "$checkout/LICENSE" ]; then
        fail "$checkout has no LICENSE, which has to go along with the copies"
    fi
    local target="$expected/$component"
    /bin/mkdir -p "$target"
    /bin/cp "$checkout/LICENSE" "$target/LICENSE"
    local status=$?
    if [ "$status" -ne 0 ]; then
        fail "cannot copy $checkout/LICENSE"
    fi
    {
        printf '# %s (copy)\n\n' "$name"
        printf 'The files of `web/%s/src` of the %s repository (github.com/abra-code/%s, Apache License 2.0), unchanged. ' "$component" "$name" "$name"
        printf 'Do not edit them here: `Scripts/sync-web-components.sh` writes this folder.\n'
    } > "$target/README.md"
    local file files
    files="$(list "$source" -name '*.js' -o -name '*.css')"
    if [ -z "$files" ]; then
        fail "$source has no files"
    fi
    while IFS= read -r file; do
        /bin/mkdir -p "$(/usr/bin/dirname "$target/$file")"
        /bin/cp "$source/$file" "$target/$file"
        status=$?
        if [ "$status" -ne 0 ]; then
            fail "cannot copy $source/$file"
        fi
    done <<LIST
$files
LIST
}

# The files in a folder that fit the conditions of find, one on each line, without the folder.
list() {
    local folder="$1"
    shift
    (cd "$folder" && /usr/bin/find . -type f \( "$@" \)) | /usr/bin/sed 's#^\./##' | LC_ALL=C /usr/bin/sort
}

# Makes web/<component> the same as $expected/<component>, or only says where it is not.
compare() {
    local component="$1"
    local target="$repository/web/$component"
    local file files status
    files="$(list "$expected/$component" -name '*')"
    while IFS= read -r file; do
        if [ -f "$target/$file" ]; then
            /usr/bin/cmp -s "$expected/$component/$file" "$target/$file"
            status=$?
            if [ "$status" -eq 0 ]; then
                continue
            fi
        fi
        differences=$((differences + 1))
        if [ "$is_check" -eq 1 ]; then
            printf 'not current: web/%s/%s\n' "$component" "$file"
            continue
        fi
        /bin/mkdir -p "$(/usr/bin/dirname "$target/$file")"
        /bin/cp "$expected/$component/$file" "$target/$file"
        status=$?
        if [ "$status" -ne 0 ]; then
            fail "cannot write $target/$file"
        fi
        printf 'written: web/%s/%s\n' "$component" "$file"
    done <<LIST
$files
LIST
    if [ ! -d "$target" ]; then
        return
    fi
    # Only files of the kinds that are copied, so that nothing else somebody has put there is lost.
    files="$(list "$target" -name '*.js' -o -name '*.css')"
    while IFS= read -r file; do
        if [ -z "$file" ] || [ -f "$expected/$component/$file" ]; then
            continue
        fi
        differences=$((differences + 1))
        if [ "$is_check" -eq 1 ]; then
            printf 'no longer in its repository: web/%s/%s\n' "$component" "$file"
            continue
        fi
        /bin/rm "$target/$file"
        status=$?
        if [ "$status" -ne 0 ]; then
            fail "cannot remove $target/$file"
        fi
        printf 'removed: web/%s/%s\n' "$component" "$file"
    done <<LIST
$files
LIST
}

expected=""
repository="$(cd "$(/usr/bin/dirname "$0")/.." && pwd)"
if [ -z "$repository" ]; then
    fail "cannot find the repository of $0"
fi
parent="$(/usr/bin/dirname "$repository")"
richtext="$parent/RichText"
diffview="$parent/DiffView"
is_check=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            is_check=1
            ;;
        --richtext|--diffview)
            if [ -z "$2" ]; then
                fail "$1 needs a folder"
            fi
            if [ "$1" = "--richtext" ]; then
                richtext="$2"
            else
                diffview="$2"
            fi
            shift
            ;;
        -h|--help)
            /usr/bin/sed -n '2,13s/^# \{0,1\}//p' "$0"
            exit 0
            ;;
        *)
            fail "unknown argument $1; --help tells the usage"
            ;;
    esac
    shift
done

expected="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/chatview-web-components.XXXXXX")"
if [ -z "$expected" ]; then
    fail "cannot make a temporary folder"
fi
differences=0
collect richtext RichText "$richtext"
collect diffview DiffView "$diffview"
compare richtext
compare diffview
/bin/rm -rf "$expected"

if [ "$differences" -eq 0 ]; then
    printf 'web/richtext and web/diffview are current\n'
elif [ "$is_check" -eq 1 ]; then
    printf 'Scripts/sync-web-components.sh brings them up to date.\n'
    exit 1
fi
exit 0
