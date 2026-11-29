#!/usr/bin/fish

# Publishes this host's own global IPv6 address to a dynamic-DNS provider as an AAAA record.
#
# Settings come from a JSON object in the conf file:
#   endpoint   the provider's dyndns2 update URL
#   hostname   the hostname to update (also the basic-auth username)
#   username   optional override for the basic-auth username (defaults to hostname)
#   wan_iface  optional interface override (defaults to the IPv6 default-route interface)

set conf_file /etc/dyndns.json

function die --description 'Report an error and abort'
    echo $argv >&2
    exit 1
end

function conf_get --argument-names key --description 'Value of a top-level key, empty when absent'
    jq -r --arg key $key '.[$key] // empty' $conf_file
end

function require_config --description 'Load config and abort if anything is missing'
    jq empty $conf_file
    or die "Config file $conf_file missing or not valid JSON"

    for key in endpoint hostname wan_iface
        set --global conf_$key (conf_get $key)
    end
    for key in endpoint hostname
        set --local value conf_$key
        test -n "$$value"
        or die "$key is not set in $conf_file"
    end

    set --global conf_username (jq -r '.username // .hostname' $conf_file)

    set --query CREDENTIALS_DIRECTORY STATE_DIRECTORY
    or die "CREDENTIALS_DIRECTORY or STATE_DIRECTORY is not set; run via the systemd unit"

    set --global cache_file $STATE_DIRECTORY/last-ip6

    set --global password_file $CREDENTIALS_DIRECTORY/dyndns-password
    test -r $password_file
    or die "DynDNS password credential not found at $password_file"
end

function read_password --description 'Provider password from the systemd credential'
    string trim (cat $password_file)
end

function detect_wan_iface --description 'WAN interface: explicit override, otherwise the IPv6 default route'
    if test -n "$conf_wan_iface"
        echo $conf_wan_iface
    else
        ip -j -6 route show default | jq -r '.[0].dev // empty'
    end
end

function global_ip6 --argument-names iface --description 'Stable global unicast address (not temporary, deprecated, or unique-local); EUI-64 keeps its suffix across prefix rotations'
    ip -j -6 addr show dev $iface | jq -r '
        [ .[0].addr_info[]
          | select(.family == "inet6" and .scope == "global")
          | select(.temporary != true and .deprecated != true)
          | select(.local | test("^f[cd]") | not)
          | .local ] | first // empty'
end

function address_unchanged --argument-names ip6 --description 'True when the cached address still matches; providers penalize no-change updates'
    test -r $cache_file
    and test (string trim (cat $cache_file)) = "$ip6"
end

function publish_update --argument-names ip6 --description 'Update the AAAA record (myip carries IPv6)'
    set --local url "$conf_endpoint?hostname=$conf_hostname&myip=$ip6"
    # Credentials go through curl's config on stdin so they never reach a process's arguments.
    set --local credentials (string join : $conf_username (read_password) | string replace --all '\\' '\\\\' | string replace --all '"' '\\"')
    set --local response (printf 'user = "%s"\n' $credentials | curl --silent --show-error --fail --config - $url)
    or die "DynDNS update request failed (curl exit $status): $response"

    switch $response
        case 'good*' 'nochg*'
            echo "Provider accepted update for $conf_hostname -> $ip6 ($response)"
            printf '%s\n' $ip6 >$cache_file
        case '*'
            die "Provider rejected update: $response"
    end
end

require_config

set wan_iface (detect_wan_iface)
test -n "$wan_iface"
or die "Could not determine the WAN interface"

set ip6 (global_ip6 $wan_iface)
test -n "$ip6"
or die "No global IPv6 address found on $wan_iface"

if address_unchanged $ip6
    echo "IPv6 unchanged ($ip6); nothing to do"
    exit 0
end

publish_update $ip6
