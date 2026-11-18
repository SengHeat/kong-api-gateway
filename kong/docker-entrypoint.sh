#!/bin/sh
# -----------------------------------------------------------------------------
#  Renders the declarative config template (kong.yml) with environment
#  variables, then hands over to Kong's original entrypoint.
#
#    ${VAR}       -> value of $VAR            (fails if unset)
#    ${LIST:VAR}  -> "a", "b", "c" from VAR=a,b,c
#    ${PEM:VAR}   -> "-----BEGIN PUBLIC KEY-----\n...\n-----END PUBLIC KEY-----"
#                    from a one-line base64 key (e.g. Keycloak realm public key)
#
#  Lines starting with "#" (YAML comments) are left untouched.
# -----------------------------------------------------------------------------
set -eu

TEMPLATE="${KONG_DECLARATIVE_TEMPLATE:-/kong/declarative/kong.yml}"
OUTPUT="${KONG_DECLARATIVE_CONFIG:-/tmp/kong.yml}"

perl -ne '
  if (/^\s*#/) { print; next }
  s{\$\{(LIST:|PEM:)?([A-Za-z_][A-Za-z0-9_]*)\}}{
    my ($mod, $name) = ($1 // "", $2);
    die "[render-config] missing environment variable: $name\n"
      unless defined $ENV{$name} && length $ENV{$name};
    my $v = $ENV{$name};
    if ($mod eq "PEM:") {
      $v =~ s/-----[A-Z ]+-----//g;   # accept a full PEM too
      $v =~ s/\\n|\s+//g;
      die "[render-config] $name is not valid base64\n" unless $v =~ m{^[A-Za-z0-9+/]+=*$};
      $v = join("\\n", "-----BEGIN PUBLIC KEY-----", ($v =~ /(.{1,64})/g), "-----END PUBLIC KEY-----");
      $v = "\"$v\"";
    } elsif ($mod eq "LIST:") {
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
