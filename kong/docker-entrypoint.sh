#!/bin/sh
# -----------------------------------------------------------------------------
#  Renders the declarative config template (kong.yml) with environment
#  variables, then hands over to Kong's original entrypoint.
#
#    ${VAR}       -> value of $VAR            (fails if unset)
#    ${LIST:VAR}  -> "a", "b", "c" from VAR=a,b,c
#
#  Lines starting with "#" (YAML comments) are left untouched.
# -----------------------------------------------------------------------------
set -eu

TEMPLATE="${KONG_DECLARATIVE_TEMPLATE:-/kong/declarative/kong.yml}"
OUTPUT="${KONG_DECLARATIVE_CONFIG:-/tmp/kong.yml}"

perl -ne '
  if (/^\s*#/) { print; next }
  s{\$\{(LIST:)?([A-Za-z_][A-Za-z0-9_]*)\}}{
    my ($list, $name) = ($1, $2);
    die "[render-config] missing environment variable: $name\n"
      unless defined $ENV{$name} && length $ENV{$name};
    my $v = $ENV{$name};
    if ($list) {
      my @items;
      for my $item (split /,/, $v) {
        $item =~ s/^\s+|\s+$//g;
        next unless length $item;
        $item =~ s/(["\\])/\\$1/g;
        push @items, "\"$item\"";
      }
      $v = join(", ", @items);
    }
    $v
  }ge;
  print;
' "$TEMPLATE" > "$OUTPUT"

echo "[render-config] rendered $TEMPLATE -> $OUTPUT"

# Optional: pass "validate" as the first arg to only parse the config and exit.
if [ "${1:-}" = "validate" ]; then
  exec kong config parse "$OUTPUT"
fi

exec /docker-entrypoint.sh "$@"
