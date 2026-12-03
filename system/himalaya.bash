#!/usr/bin/bash

NC='\033[0m'       # no colour (reset)
ARG='\033[0;31m'   # red
TXT='\033[1;32m'   # green, or 0;32m for darker green
SYM='→' # right arrow
UNREAD='●' # marks folders containing unread messages

# Folders skipped when listing unread messages across all folders
SKIP_FOLDERS='^(Trash|Spam|Sent|Drafts|OUTBOX)$'

# Print "<count><TAB><folder>" for every folder of account $1 (count of unread
# messages, queried in parallel).
folder_counts () {
    himalaya -a "$1" --json mailbox list | jq -r '.mailboxes[].id' |
        xargs -d '\n' -P 8 -I{} bash -c '
            n=$(himalaya -a "$1" --json envelope search -m "$2" not flag seen 2>/dev/null | jq ".envelopes | length")
            printf "%s\t%s\n" "${n:-0}" "$2"' _ "$1" {} | sort -f -t$'\t' -k2
}

# List all folders of account $1, marking those with unread messages
list_folders () {
    echo -e "${SYM} ${TXT}$1${NC} (folders)"
    folder_counts "$1" | while IFS=$'\t' read -r n f; do
        if [ "$n" -gt 0 ]; then
            echo -e "${ARG}${UNREAD}${NC} ${f} (${n})"
        else
            echo "  ${f}"
        fi
    done
}

# List unread messages in all (non-skipped) folders of account $1
list_unread () {
    echo -e "${SYM} ${TXT}$1${NC} (unread)"
    local n f found=0
    while IFS=$'\t' read -r n f; do
        [[ "$f" =~ $SKIP_FOLDERS ]] && continue
        [ "$n" -gt 0 ] || continue
        found=1
        echo -e "\n${ARG}${UNREAD}${NC} ${TXT}${f}${NC} (${n})"
        himalaya -a "$1" envelope search -m "$f" not flag seen
    done < <(folder_counts "$1")
    [ "$found" -eq 1 ] || echo "No unread messages"
}

DEFAULT_ACCOUNT="email"
DEFAULT_FOLDER="inbox"

show_help () {
    echo -e "${TXT}himalaya.bash${NC}\n"
    echo "Usage: email [<account> [<option>] [<arg>] [<folder>]]"
    echo
    echo "  (no arguments)          List unread messages in all folders of the default account ('${DEFAULT_ACCOUNT}')"
    echo "  all                     List unread messages of all configured accounts"
    echo "  help, -h, --help        Show this help"
    echo "  <account>               List unread messages in all folders of the given account"
    echo "  <account> folders       List all folders, marking those with unread messages (${UNREAD})"
    echo "  <account> ls [<folder>] List <folder> of the given account"
    echo "  <account> <id> [<folder>]"
    echo "                          Read message <id>, paged through less"
    echo "                          (a 1-2 digit <id> reads that row of the folder listing)"
    echo "  <account> d <id> [<folder>]"
    echo "                          Delete message <id>"
    echo "  <account> ss <string> [<folder>]"
    echo "                          Search message subjects for <string>"
    echo "  <account> sb <string> [<folder>]"
    echo "                          Search message bodies for <string>"
    echo
    echo "<folder> is an optional final argument, defaulting to '${DEFAULT_FOLDER}'."
    echo "<account> is the name of an account configured in himalaya."
    echo "It may be omitted for ls, d, ss, sb, and <id>, in which case the default"
    echo "account ('${DEFAULT_ACCOUNT}') is used, e.g. 'email 123' or 'email ss invoice'."
    echo "Consequently, accounts must not be named d, ss, sb, ls, folders, all, or be purely numeric."
}

# If the first arg is a command (ls, d, ss, sb, folders) or a message id rather than an
# account name, prepend the default account so the positional logic below works.
# With no args at all, also use the default account.
if [ "$#" -eq 0 ] || [[ "$1" =~ ^(d|ss|sb|ls|folders)$ ]] || [[ "$1" =~ ^[0-9]+$ ]]; then
    set -- "$DEFAULT_ACCOUNT" "$@"
fi

if [ "$1" == "help" ] || [ "$1" == "-h" ] || [ "$1" == "--help" ]; then
    show_help
elif [ "$1" == "all" ]; then # no args: check all accounts
    list_unread email
    # ... add further accounts here
elif [ "$2" == "" ]; then # account only: list unread in all folders
    list_unread "$1"
elif [ "$2" == "folders" ]; then # list all folders, marking unread
    list_folders "$1"
elif [ "$2" == "ls" ]; then # list folder $3
    folder="${3:-$DEFAULT_FOLDER}"
    echo -e "${SYM} ${TXT}$1${NC} (${folder})"
    himalaya -a "$1" envelope list -m "$folder"
elif [ "$2" == "d" ]; then # delete message with id $3 from folder $4
    himalaya -a "$1" message delete -m "${4:-$DEFAULT_FOLDER}" "$3"
elif [ "$2" == "ss" ]; then # search subject lines for $3 in folder $4
    himalaya -a "$1" envelope search -m "${4:-$DEFAULT_FOLDER}" subject "$3"
elif [ "$2" == "sb" ]; then # search message bodies for $3 in folder $4
    himalaya -a "$1" envelope search -m "${4:-$DEFAULT_FOLDER}" body "$3"
else # anything else is a message id: read it in a pager (folder $3)
    id="$2"
    folder="${3:-$DEFAULT_FOLDER}"
    if [[ "$id" =~ ^[0-9]{1,2}$ ]]; then
        # short number: position in the folder listing (1 = most recent)
        id=$(himalaya -a "$1" --json envelope list -m "$folder" | jq -r ".envelopes[$((id - 1))].id // empty")
        if [ -z "$id" ]; then
            echo "No message at position $2 in the ${folder} listing" >&2
            exit 1
        fi
    fi
    himalaya -a "$1" message read -m "$folder" "$id" | less
fi
