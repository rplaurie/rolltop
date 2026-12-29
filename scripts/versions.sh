# Functions for versions, for other scripts to source. Each version is three numbers.

# Prints the highest of the versions on standard input, or nothing if there is none.
highest_version() { sort -V | tail -n 1; }

# Prints the version with its last number raised.
raise_version() { echo "${1%.*}.$((${1##*.} + 1))"; }

# Whether the first version is higher than the second.
is_higher() { [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | highest_version)" == "$1" ]]; }

# Prints the versions of the releases among the tags that `git tag` lists with these options.
released_versions() { git tag "$@" | sed -nE 's/^v([0-9]+\.[0-9]+\.[0-9]+)$/\1/p'; }
