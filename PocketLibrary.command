#!/usr/bin/perl
#
#  ____            _        _     _ _
# |  _ \ ___   ___| | _____| |_  | (_) |__  _ __ __ _ _ __ _   _
# | |_) / _ \ / __| |/ / _ \ __| | | | '_ \| '__/ _` | '__| | | |
# |  __/ (_) | (__|   <  __/ |_  | | | |_) | | | (_| | |  | |_| |
# |_|   \___/ \___|_|\_\___|\__| |_|_|_.__/|_|  \__,_|_|   \__, |
#                                                          |___/
#
# Pocket Library — a friendly manager for your Analogue Pocket SD card.
# A single-file app: no install, no dependencies (uses only what macOS ships).
#
# HOW TO USE:
#   1. Put your Analogue Pocket micro SD card in your Mac.
#   2. Double-click this file.  (First time: right-click > Open to bypass Gatekeeper.)
#   3. Your browser opens the app. Close the Terminal window to quit.
#
# It auto-finds your card, shows your games by system, adds new games,
# backs up saves, flags missing BIOS files, frees up space, and more.
#
# macOS only. Made to be shared — drop it on GitHub and anyone can use it.
# -----------------------------------------------------------------------------

use strict;
use warnings;
use IO::Socket::INET;
use JSON::PP;
use File::Find;
use File::Copy qw(copy move);
use File::Path qw(make_path);
use POSIX qw(strftime);

$| = 1;
chdir($ENV{HOME} // '/tmp');   # don't hold the card busy, so Eject works even if launched from it
my $JSON  = JSON::PP->new->utf8->canonical->allow_nonref;
my $TOKEN = gen_token();
my %EXTMAP;            # lazily built: extension -> [platform_ids]
my $EXTMAP_BUILT = 0;
my %ARCHIVE_IDX;       # lazily built: lc(basename) -> [ {path,size} ]
my $ARCHIVE_LOADED = 0;
my $ARCHIVE_ITEM = 'openFPGA-Files';   # community archive Pocket Sync uses; swap to use another source
my @CATALOG; my $CATALOG_LOADED = 0;   # lazily built: community openFPGA core inventory
my $CATALOG_URL = 'https://openfpga-cores-inventory.github.io/analogue-pocket/api/v2/cores.json';
# NOTE: these constant tables must live BEFORE the accept loop below — a `my %H = (...)`
# placed after it never runs its initializer (the loop never returns), leaving the hash empty.
my %LIBRETRO = (       # platform_id -> libretro thumbnail folder, for box-art lookups
    gb=>'Nintendo - Game Boy', gbc=>'Nintendo - Game Boy Color', gba=>'Nintendo - Game Boy Advance',
    sgb=>'Nintendo - Game Boy Color', nes=>'Nintendo - Nintendo Entertainment System',
    snes=>'Nintendo - Super Nintendo Entertainment System', poke_mini=>'Nintendo - Pokemon Mini',
    genesis=>'Sega - Mega Drive - Genesis', sms=>'Sega - Master System - Mark III', gg=>'Sega - Game Gear',
    sg1000=>'Sega - SG-1000', pce=>'NEC - PC Engine - TurboGrafx 16', pcecd=>'NEC - PC Engine CD - TurboGrafx-CD',
    lynx=>'Atari - Lynx', '2600'=>'Atari - 2600', '7800'=>'Atari - 7800', ng=>'SNK - Neo Geo',
    wonderswan=>'Bandai - WonderSwan', coleco=>'Coleco - ColecoVision', intv=>'Mattel - Intellivision',
    vectrex=>'GCE - Vectrex', supervision=>'Watara - Supervision', arduboy=>'Arduboy Inc - Arduboy',
);
my %EXT_PLATFORM = (   # fallback hints: place a ROM (and suggest a core) even when no installed core claims the type
    gb=>'gb', gbc=>'gbc', gba=>'gba',
    nes=>'nes', fds=>'nes',
    sfc=>'snes', smc=>'snes',
    md=>'genesis', gen=>'genesis', smd=>'genesis',
    sms=>'sms', gg=>'gg', sg=>'sg1000',
    pce=>'pce', sgx=>'pce',
    lnx=>'lynx', ws=>'wonderswan', wsc=>'wonderswan',
    col=>'coleco', int=>'intv', vec=>'vectrex', min=>'poke_mini',
    a26=>'2600', a78=>'7800',
);

# ---- start local server on a random free port, localhost only ----
my $srv = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', LocalPort => 0,
    Listen => 32, ReuseAddr => 1, Proto => 'tcp',
) or die "Could not start Pocket Library: $!\n";
my $PORT = $srv->sockport;
my $URL  = "http://127.0.0.1:$PORT/?t=$TOKEN";

print <<"BANNER";

  Pocket Library is running.
  ---------------------------------------------------------
  Opening in your browser:  http://127.0.0.1:$PORT
  Keep this window open while you use the app.
  Close this Terminal window (or press Ctrl-C) to quit.
  ---------------------------------------------------------

BANNER

system("open", $URL);

while (my $cli = $srv->accept) {
    eval { handle($cli); 1 } or do { warn "req error: $@\n" if $@ };
    close $cli;
}

# ============================ HTTP plumbing ============================
sub handle {
    my ($c) = @_;
    my ($method, $uri, $clen);
    {
        local $/ = "\r\n";              # CRLF separator ONLY while reading request line + headers
        my $reqline = <$c>;
        return unless defined $reqline;
        $reqline =~ s/\r?\n$//;
        ($method, $uri) = split /\s+/, $reqline;
        return unless defined $uri;
        while (my $l = <$c>) {
            last if $l eq "\r\n" || $l eq "\n";
            $clen = $1 if $l =~ /^Content-Length:\s*(\d+)/i;
        }
    }   # $/ restored to default "\n" — so `df` and other list-context backticks parse correctly
    my $body = '';
    if ($clen) {                                      # read the request body (e.g. a pasted image upload)
        $clen = 25_000_000 if $clen > 25_000_000;     # sanity cap
        my $got = 0;
        while ($got < $clen) {
            my $chunk; my $n = read($c, $chunk, $clen - $got);
            last if !defined $n || $n == 0;
            $body .= $chunk; $got += $n;
        }
    }
    my ($path, $qs) = split /\?/, $uri, 2;
    my %q = parse_qs($qs // '');
    route($c, $method, $path, \%q, $body);
}

sub route {
    my ($c, $method, $path, $q, $body) = @_;

    return reply($c, 200, 'text/html; charset=utf-8', page()) if $path eq '/';
    return reply($c, 404, 'text/plain', 'not found') if $path eq '/favicon.ico';

    # everything below is token-protected
    if (($q->{t} // '') ne $TOKEN) { return reply($c, 403, 'text/plain', 'forbidden'); }

    if ($path eq '/quit') {
        reply($c, 200, 'text/plain', 'bye');
        print "\n  Pocket Library closed. You can close this window.\n";
        exit 0;
    }
    if ($path eq '/shot') { return serve_shot($c, $q->{p} // ''); }
    if ($path eq '/art')  { return serve_art($c, $q); }
    if ($path eq '/api/setart') {
        return reply($c, 200, 'application/json; charset=utf-8',
            $JSON->encode(api_setart($q->{system} // '', $q->{file} // '', $body)));
    }

    if ($path =~ m{^/api/(\w+)$}) {
        my $ep = $1;
        my $data =
            $ep eq 'state'    ? api_state()
          : $ep eq 'required' ? api_required()
          : $ep eq 'storage'  ? api_storage()
          : $ep eq 'screens'  ? api_screens()
          : $ep eq 'add'      ? api_add()
          : $ep eq 'backup'   ? api_backup()
          : $ep eq 'clean'    ? api_clean()
          : $ep eq 'reveal'   ? api_reveal($q->{key} // 'card')
          : $ep eq 'openurl'  ? api_openurl($q->{url} // '')
          : $ep eq 'reset'    ? api_reset($q->{confirm} // '')
          : $ep eq 'setup'    ? api_setup($q->{vol} // '')
          : $ep eq 'eject'    ? api_eject()
          : $ep eq 'catalog'  ? api_catalog()
          : $ep eq 'coreinstall'   ? api_coreinstall($q->{id} // '')
          : $ep eq 'coreuninstall' ? api_coreuninstall($q->{id} // '')
          : $ep eq 'coreessential' ? api_coreessential()
          : $ep eq 'coresweep'     ? api_coresweep()
          : $ep eq 'fetchone' ? api_fetchone($q->{system} // '', $q->{file} // '')
          : $ep eq 'rename'   ? api_rename($q->{system} // '', $q->{rel} // '', $q->{new} // '')
          : $ep eq 'delete'   ? api_delete($q->{system} // '', $q->{rel} // '')
          : $ep eq 'revealfile' ? api_revealfile($q->{system} // '', $q->{rel} // '')
          :                     { error => 'unknown endpoint' };
        return reply($c, 200, 'application/json; charset=utf-8', $JSON->encode($data));
    }
    reply($c, 404, 'text/plain', 'not found');
}

sub reply {
    my ($c, $status, $ctype, $body) = @_;
    my %m = (200=>'OK',400=>'Bad Request',403=>'Forbidden',404=>'Not Found',500=>'Error');
    $body //= '';
    print $c "HTTP/1.1 $status $m{$status}\r\n";
    print $c "Content-Type: $ctype\r\n";
    print $c "Content-Length: " . length($body) . "\r\n";
    print $c "Cache-Control: no-store\r\nConnection: close\r\n\r\n";
    print $c $body;
}

sub serve_shot {
    my ($c, $rel) = @_;
    my $card = card();
    return reply($c, 404, 'text/plain', 'no card') unless $card;
    $rel = urldecode($rel);
    return reply($c, 403, 'text/plain', 'bad path') if $rel =~ /\.\./ || $rel =~ m{^/};
    my $f = "$card/$rel";
    return reply($c, 404, 'text/plain', 'missing') unless -f $f;
    my $ct = $f =~ /\.png$/i ? 'image/png' : 'image/jpeg';
    open my $fh, '<:raw', $f or return reply($c, 500, 'text/plain', 'err');
    local $/; my $bytes = <$fh>; close $fh;
    reply($c, 200, $ct, $bytes);
}

# ============================ API endpoints ============================
sub api_state {
    my $card = card();
    return { card => undef, setupCandidates => candidates() } unless $card;
    my ($plats, $assets, $coresd) = ("$card/Platforms", "$card/Assets", "$card/Cores");

    my @systems; my ($total_games, $inuse) = (0, 0);
    my ($support, $misscount) = core_files();
    my @pfiles = dirlist_files($plats, qr/\.json$/);
    for my $id (sort @pfiles) {
        (my $pid = $id) =~ s/\.json$//;
        my $meta = read_json("$plats/$id") or next;
        my $pm = $meta->{platform} or next;
        my ($n, $bytes, $games) = scan_games("$assets/$pid", $support->{$pid});
        $total_games += $n; $inuse++ if $n > 0;
        push @systems, {
            id => $pid, name => ($pm->{name} // $pid),
            manufacturer => ($pm->{manufacturer} // ''),
            year => ($pm->{year} // ''),
            category => bucket($pm->{category} // 'Other'),
            count => $n, size => human($bytes), bytes => $bytes,
            games => $games, missingFiles => ($misscount->{$pid} // 0),
        };
    }

    my @cores;
    my @cdirs = dirlist_dirs($coresd);
    for my $cn (sort @cdirs) {
        my $cj = read_json("$coresd/$cn/core.json") or next;
        my $m = $cj->{core}{metadata} or next;
        push @cores, {
            id => $cn, author => ($m->{author} // ''),
            version => ($m->{version} // ''), shortname => ($m->{shortname} // $cn),
            description => ($m->{description} // ''), url => ($m->{url} // ''),
            platform => (($m->{platform_ids} || [])->[0] // ''),
        };
    }

    my $vol = $card; $vol =~ s{^.*/}{};
    my ($used, $free, $total) = disk($card);
    my $saves = count_under("$card/Saves", qr/\.(sav|srm)$/i);
    my $shots = count_under("$card/Memories", qr/\.(png|jpe?g)$/i);

    return {
        card => { volume => $vol, path => $card,
                  firmware => firmware($card),
                  used => human($used), free => human($free), total => human($total),
                  usedPct => ($total ? int(100 * $used / $total) : 0) },
        totals => { games => $total_games, inUse => $inuse,
                    systems => scalar(@systems), cores => scalar(@cores),
                    saves => $saves, screenshots => $shots },
        systems => \@systems,
        cores   => \@cores,
    };
}

sub required_list {
    my $card = card(); return [] unless $card;
    my ($coresd, $assets) = ("$card/Cores", "$card/Assets");
    my (%seen, @items);
    for my $cn (dirlist_dirs($coresd)) {
        my $cj = read_json("$coresd/$cn/core.json") or next;
        my $dj = read_json("$coresd/$cn/data.json") or next;
        my $pid = (($cj->{core}{metadata}{platform_ids} || [])->[0]) or next;
        for my $s (@{ $dj->{data}{data_slots} || [] }) {
            next unless $s->{required};
            my $fn = $s->{filename};
            next unless defined $fn && length $fn;
            my $key = "$pid/$fn"; next if $seen{$key}++;
            push @items, {
                system => $pid, file => $fn, label => ($s->{name} // 'Support file'),
                present => ((-e "$assets/$pid/common/$fn") ? 1 : 0),
                size  => tonum($s->{size_exact} // $s->{size_maximum}),
                exact => (defined $s->{size_exact} ? 1 : 0),
            };
        }
    }
    @items = sort { $a->{present} <=> $b->{present} || $a->{system} cmp $b->{system} } @items;
    return \@items;
}

sub api_required {
    my $list = required_list();
    my @items = map { {
        system => $_->{system}, file => $_->{file}, label => $_->{label},
        present => ($_->{present} ? JSON::PP::true : JSON::PP::false),
    } } @$list;
    my $missing = grep { !$_->{present} } @$list;
    return { items => \@items, missing => $missing, total => scalar(@$list) };
}

sub safe_rel  { my ($r) = @_; return ($r ne '' && $r !~ /\.\./ && $r !~ m{^/}); }
sub safe_name { my ($n) = @_; return ($n ne '' && $n !~ m{[/\\]} && $n !~ /\.\./); }
sub api_rename {
    my ($system, $rel, $new) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    return { error => 'Invalid name.' } unless $system =~ /^[A-Za-z0-9_.\-]+$/ && safe_rel($rel) && safe_name($new);
    my $old = "$card/Assets/$system/$rel";
    return { error => 'File not found.' } unless -f $old;
    (my $dir = $old) =~ s{/[^/]+$}{};
    my $newpath = "$dir/$new";
    return { error => 'A file with that name already exists.' } if -e $newpath && lc($newpath) ne lc($old);
    rename($old, $newpath) or return { error => "Rename failed: $!" };
    (my $oldbase = $old) =~ s{.*/}{}; unlink "$dir/._$oldbase";
    (my $newrel = $rel) =~ s{[^/]+$}{$new};
    return { ok => JSON::PP::true, rel => $newrel, name => $new };
}
sub api_delete {
    my ($system, $rel) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    return { error => 'Invalid request.' } unless $system =~ /^[A-Za-z0-9_.\-]+$/ && safe_rel($rel);
    my $f = "$card/Assets/$system/$rel";
    return { error => 'File not found.' } unless -f $f;
    (my $dir = $f) =~ s{/[^/]+$}{}; (my $base = $f) =~ s{.*/}{};
    unlink $f or return { error => "Delete failed: $!" };
    unlink "$dir/._$base";
    return { ok => JSON::PP::true };
}
sub api_revealfile {
    my ($system, $rel) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    return { error => 'Invalid request.' } unless $system =~ /^[A-Za-z0-9_.\-]+$/ && safe_rel($rel);
    my $f = "$card/Assets/$system/$rel";
    return { error => 'File not found.' } unless -e $f;
    system("open", "-R", $f);
    return { ok => JSON::PP::true };
}
sub art_safe { my ($s, $f) = @_; return ($s =~ /^[A-Za-z0-9_.\- ]+$/ && length $f && $f !~ m{[/\\]} && $f !~ /\.\./); }
sub custom_art_path {              # a user-pasted cover for this exact ROM, if one was saved
    my ($card, $system, $file) = @_;
    return undef unless $card && art_safe($system, $file);
    my $dir = "$card/.pocketlibrary/art/$system";
    for my $e (qw(png jpg jpeg gif webp)) { my $p = "$dir/$file.$e"; return $p if -f $p; }
    return undef;
}
sub api_setart {                   # save a pasted image as custom box art for one game
    my ($system, $file, $body) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    return { error => 'Invalid request.' } unless art_safe($system, $file);
    return { error => 'No image data received.' } unless defined $body && length($body) > 12;
    my $ext = substr($body,0,8) eq "\x89PNG\r\n\x1a\n"                       ? 'png'
            : substr($body,0,3) eq "\xFF\xD8\xFF"                            ? 'jpg'
            : substr($body,0,4) eq 'GIF8'                                    ? 'gif'
            : (substr($body,0,4) eq 'RIFF' && substr($body,8,4) eq 'WEBP')  ? 'webp' : '';
    return { error => 'Clipboard image must be PNG, JPEG, GIF, or WebP.' } unless $ext;
    my $dir = "$card/.pocketlibrary/art/$system";
    make_path($dir) unless -d $dir;
    unlink "$dir/$file.$_" for qw(png jpg jpeg gif webp);   # clear any previous art so the new one wins
    open my $fh, '>:raw', "$dir/$file.$ext" or return { error => "Couldn't save the image." };
    print $fh $body; close $fh;
    return { ok => JSON::PP::true, ext => $ext };
}
sub serve_art {
    my ($c, $q) = @_;
    my $system = $q->{system} // ''; my $name = $q->{file} // '';
    if (my $cp = custom_art_path(card(), $system, $name)) {   # a pasted cover always wins over the online one
        my $ct = $cp =~ /\.png$/i ? 'image/png' : $cp =~ /\.(jpe?g)$/i ? 'image/jpeg'
               : $cp =~ /\.gif$/i ? 'image/gif' : 'image/webp';
        open my $fh, '<:raw', $cp or return reply($c, 404, 'text/plain', 'err');
        local $/; my $b = <$fh>; close $fh;
        return reply($c, 200, $ct, $b);
    }
    my $folder = $LIBRETRO{$system};
    return reply($c, 404, 'text/plain', 'no art') unless $folder && length $name;
    $name =~ s/\.[^.]+$//;
    my $url = 'https://thumbnails.libretro.com/' . url_encode_path($folder) . '/Named_Boxarts/' . url_encode_path($name) . '.png';
    my $tmp = "/tmp/pla_${$}_" . int(rand(1e6)) . '.png';
    my $rc = system("curl", "-sL", "--fail", "--max-time", "20", "-o", $tmp, $url);
    if ($rc != 0 || !-s $tmp) { unlink $tmp; return reply($c, 404, 'text/plain', 'no art'); }
    open my $fh, '<:raw', $tmp or return reply($c, 404, 'text/plain', 'err');
    local $/; my $bytes = <$fh>; close $fh; unlink $tmp;
    reply($c, 200, 'image/png', $bytes);
}
sub download_base { "https://archive.org/download/$ARCHIVE_ITEM" }
sub load_archive {
    return 1 if $ARCHIVE_LOADED;
    my $json = `curl -s --max-time 30 "https://archive.org/metadata/$ARCHIVE_ITEM" 2>/dev/null`;
    my $d = eval { $JSON->decode($json) } or return 0;
    for my $f (@{ $d->{files} || [] }) {
        my $name = $f->{name}; next unless defined $name;
        (my $base = $name) =~ s{^.*/}{};
        push @{ $ARCHIVE_IDX{lc $base} }, { path => $name, size => (($f->{size} // 0) + 0) };
    }
    $ARCHIVE_LOADED = 1;
    return 1;
}
sub url_encode_path {
    my ($p) = @_;
    my @seg = split m{/}, $p, -1;
    s/([^A-Za-z0-9._~\-])/sprintf("%%%02X",ord($1))/ge for @seg;
    return join '/', @seg;
}
sub api_fetchone {
    my ($system, $file) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    return { error => 'bad request' }
        unless $system =~ /^[A-Za-z0-9_.\-]+$/ && length $file && $file !~ m{[/\\]} && $file !~ /\.\./;
    my ($want) = grep { $_->{system} eq $system && $_->{file} eq $file } @{ required_list() };
    return { skip => JSON::PP::true } unless $want;
    return { ok => JSON::PP::true, already => JSON::PP::true } if $want->{present};
    load_archive() or return { failed => JSON::PP::true, reason => 'archive unreachable' };
    my $cands = $ARCHIVE_IDX{lc $file} or return { notfound => JSON::PP::true };
    my $pick;
    ($pick) = grep { $_->{size} == $want->{size} } @$cands if $want->{size} > 0;
    $pick //= $cands->[0];
    return { notfound => JSON::PP::true } unless $pick;
    my $url = download_base() . '/' . url_encode_path($pick->{path});
    my $tmp = "/tmp/plf_${$}_" . int(rand(1e6));
    my $rc = system("curl", "-sL", "--fail", "--max-time", "180", "-o", $tmp, $url);
    if ($rc != 0 || !-e $tmp) { unlink $tmp; return { failed => JSON::PP::true, reason => 'download error' }; }
    my $got = -s $tmp;
    if ($want->{exact} && $want->{size} > 0 && $got != $want->{size}) {
        unlink $tmp; return { failed => JSON::PP::true, reason => 'size mismatch' };
    }
    my $destdir = "$card/Assets/$system/common";
    make_path($destdir) unless -d $destdir;
    unless (move($tmp, "$destdir/$file") || copy($tmp, "$destdir/$file")) {
        unlink $tmp; return { failed => JSON::PP::true, reason => 'write failed' };
    }
    unlink $tmp;
    return { ok => JSON::PP::true, system => $system, file => $file, size => $got };
}

sub api_storage {
    my $card = card(); return { items => [] } unless $card;
    my @items;
    for my $d (dirlist_dirs($card)) {
        next if $d =~ /^\./;
        my $b = du_bytes("$card/$d");
        push @items, { name => $d, size => human($b), bytes => $b };
    }
    @items = sort { $b->{bytes} <=> $a->{bytes} } @items;
    my ($used, $free, $total) = disk($card);
    return { items => \@items, free => human($free), used => human($used),
             total => human($total), freeBytes => $free, totalBytes => $total };
}

sub api_screens {
    my $card = card(); return { items => [] } unless $card;
    my $dir = "$card/Memories"; my @imgs;
    if (-d $dir) {
        find({ wanted => sub {
            return unless -f $_ && /\.(png|jpe?g)$/i;
            (my $rel = $File::Find::name) =~ s{^\Q$card\E/}{};
            push @imgs, { path => $rel, name => $_ };
        }, no_chdir => 0 }, $dir);
    }
    @imgs = sort { $a->{path} cmp $b->{path} } @imgs;
    return { items => \@imgs, count => scalar(@imgs) };
}

sub api_add {
    my $card = card(); return { error => 'No card found.' } unless $card;
    build_extmap($card) unless $EXTMAP_BUILT;
    my %installed_plat;
    for my $cn (dirlist_dirs("$card/Cores")) { $installed_plat{$_} = 1 for core_platform_ids($card, $cn); }
    my $picked = osa(<<'OSA');
try
  set theFiles to choose file with prompt "Pick game ROM files to add (you can select several):" with multiple selections allowed
on error
  return ""
end try
set out to ""
repeat with f in theFiles
  set out to out & (POSIX path of f) & linefeed
end repeat
return out
OSA
    my @paths = grep { length } split /\n/, ($picked // '');
    return { added => [], skipped => [], cancelled => JSON::PP::true } unless @paths;

    my (@added, @skipped);
    for my $p (@paths) {
        $p =~ s/\s+$//;
        next unless -f $p;
        (my $base = $p) =~ s{^.*/}{};
        (my $ext = lc $base) =~ s/^.*\.//;
        my $cands = $EXTMAP{$ext} || [];
        my $pid;
        if (@$cands == 1)      { $pid = $cands->[0]; }
        elsif (grep { $_ eq $ext } @$cands) { $pid = $ext; }
        elsif (@$cands > 1)    { $pid = pick_system($ext, $cands); }
        $pid ||= $EXT_PLATFORM{$ext};        # no installed core claims it — fall back to a known system
        if (!$pid) { push @skipped, { name => $base, reason => "unknown type (.$ext)" }; next; }
        my $destdir = "$card/Assets/$pid/common";
        make_path($destdir) unless -d $destdir;
        if (copy($p, "$destdir/$base")) {
            unlink "$destdir/._$base";
            push @added, { name => $base, system => $pid, systemName => sysname($card, $pid),
                           needsCore => ($installed_plat{$pid} ? undef : $pid) };
        } else {
            push @skipped, { name => $base, reason => "copy failed" };
        }
    }
    return { added => \@added, skipped => \@skipped };
}

sub api_backup {
    my $card = card(); return { error => 'No card found.' } unless $card;
    my $src = "$card/Saves";
    return { error => 'No Saves folder on this card yet.' } unless -d $src && count_under($src, qr/./) > 0;
    my $stamp = strftime("%Y-%m-%d_%H%M", localtime);
    my $dest  = "$ENV{HOME}/Desktop/Pocket Saves Backup $stamp";
    return { error => 'Backup failed.' } unless system("cp", "-R", $src, $dest) == 0;
    return { ok => JSON::PP::true, path => $dest, count => count_under($dest, qr/\.(sav|srm)$/i) };
}

sub api_clean {
    my $card = card(); return { error => 'No card found.' } unless $card;
    my $before = (disk($card))[1];
    system("bash", "-c",
        "cd " . shq($card) . " && " .
        "find . -name '._*' -type f -delete 2>/dev/null; " .
        "find . -name '.DS_Store' -type f -delete 2>/dev/null; " .
        "rm -rf '.Spotlight-V100' '.fseventsd' '.Trashes' 'System Volume Information' 2>/dev/null; true");
    my $after = (disk($card))[1];
    my $freed = $after - $before; $freed = 0 if $freed < 0;
    return { ok => JSON::PP::true, freed => human($freed) };
}

sub api_reset {
    my ($confirm) = @_;
    my $card = card(); return { error => 'No card found.' } unless $card;
    return { error => 'Confirmation text did not match.' } unless $confirm eq 'ERASE';
    system("bash", "-c",
        "cd " . shq($card) . " || exit 1; " .
        "chflags -R nouchg Assets 2>/dev/null; " .
        "rm -rf Assets Saves Memories Settings 'GB Studio' tools hdl 'Pocket Sync' pocket-sync.json " .
        "'System Volume Information' .Spotlight-V100 .fseventsd .Trashes 2>/dev/null; " .
        "for s in gbc gb gba nes snes genesis; do mkdir -p \"Assets/\$s/common\"; done; true");
    return { ok => JSON::PP::true };
}

sub api_reveal {
    my ($key) = @_;
    my $card = card(); return { error => 'No card.' } unless $card;
    my %map = (card => $card, saves => "$card/Saves", screenshots => "$card/Memories",
               cores => "$card/Cores", assets => "$card/Assets");
    my $p = $map{$key} // $card;
    system("open", $p) if -e $p;
    return { ok => JSON::PP::true };
}

sub api_openurl {
    my ($url) = @_; $url = urldecode($url);
    return { error => 'bad url' } unless $url =~ m{^https?://};
    system("open", $url);
    return { ok => JSON::PP::true };
}

sub api_setup {
    my ($vol) = @_;
    return { error => 'Invalid volume.' } unless $vol && $vol =~ m{^/Volumes/[^/]+/?$} && -d $vol && -w $vol;
    make_path("$vol/$_") for grep { !-d "$vol/$_" } qw(Assets Cores Platforms Presets Saves Settings Memories System cfg);
    make_path("$vol/Assets/$_/common") for qw(gbc gb gba nes snes genesis);
    return { ok => JSON::PP::true, path => $vol };
}

sub api_eject {
    my $card = card();
    return { error => 'No card to eject.' } unless $card;
    return system("diskutil", "eject", $card) == 0
        ? { ok => JSON::PP::true }
        : { error => 'Could not eject — close anything using the card, then try again.' };
}

# ---- Cores: install / uninstall / prune ----
sub load_catalog {                 # community openFPGA core inventory (the list Pocket Sync browses)
    return \@CATALOG if $CATALOG_LOADED;
    my $json = `curl -s --max-time 30 "$CATALOG_URL" 2>/dev/null`;
    my $d = eval { $JSON->decode($json) } or return undef;
    @CATALOG = @{ $d->{data} || [] };
    $CATALOG_LOADED = 1;
    return \@CATALOG;
}
sub api_catalog {
    my $card = card(); return { error => 'No card found.' } unless $card;
    my $data = load_catalog() or return { error => "Couldn't reach the core catalog — check your internet connection." };
    my %installed = map { $_ => 1 } dirlist_dirs("$card/Cores");
    my @items;
    for my $c (@$data) {
        my $id = $c->{identifier} or next;
        my $pm = $c->{platform} || {};
        push @items, {
            id => $id, platform => ($c->{platform_id} // ''),
            name => ($pm->{name} // $id), manufacturer => ($pm->{manufacturer} // ''),
            year => ($pm->{year} // ''), category => bucket($pm->{category} // 'Other'),
            version => ($c->{version} // ''),
            installed => ($installed{$id} ? JSON::PP::true : JSON::PP::false),
            requiresLicense => ($c->{requires_license} ? JSON::PP::true : JSON::PP::false),
        };
    }
    @items = sort { lc($a->{name}) cmp lc($b->{name}) || lc($a->{id}) cmp lc($b->{id}) } @items;
    my $avail = grep { !$_->{installed} } @items;
    return { items => \@items, total => scalar(@items), available => $avail };
}
sub api_coreinstall {
    my ($id) = @_;
    my $card = card(); return { error => 'No card found.' } unless $card;
    return { error => 'Invalid core id.' } unless $id =~ /^[A-Za-z0-9_.\- ]+$/ && $id !~ /\.\./;
    my $data = load_catalog() or return { error => "Couldn't reach the core catalog — check your internet connection." };
    my ($c) = grep { ($_->{identifier} // '') eq $id } @$data;
    return { error => 'That core is not in the catalog.' } unless $c;
    my $url = $c->{download_url} // '';
    return { error => 'No download is available for that core.' } unless $url =~ m{^https://};
    my $tmp = "/tmp/plc_${$}_" . int(rand(1e6)) . ".zip";
    my $rc = system("curl", "-sL", "--fail", "--max-time", "300", "-o", $tmp, $url);
    if ($rc != 0 || !-s $tmp) { unlink $tmp; return { error => 'Download failed — the release may be unavailable.' }; }
    my $urc = system("unzip", "-o", "-q", $tmp, "-d", $card);   # zips lay out Cores/ Platforms/ Assets/ at the root
    unlink $tmp;
    system("rm", "-rf", "$card/__MACOSX");
    return { error => "Downloaded, but couldn't unpack the core." } if $urc != 0 || ! -d "$card/Cores/$id";
    return { ok => JSON::PP::true, id => $id, name => ($c->{platform}{name} // $id) };
}
sub core_platform_ids {
    my ($card, $id) = @_;
    my $cj = read_json("$card/Cores/$id/core.json") or return ();
    return @{ $cj->{core}{metadata}{platform_ids} || [] };
}
sub remove_core_dir {              # delete a core (and its per-core Settings); leaves Assets/games alone
    my ($card, $id) = @_;
    my $dir = "$card/Cores/$id";
    return 0 unless -d $dir;
    system("bash", "-c", "chflags -R nouchg " . shq($dir) . " 2>/dev/null; rm -rf " . shq($dir));
    return 0 if -d $dir;
    my $sdir = "$card/Settings/$id"; system("rm", "-rf", $sdir) if -d $sdir;
    return 1;
}
sub catalog_support_map {          # pid -> { lc(filename) => 1 }: BIOS/support files the catalog declares for each system
    my $data = load_catalog() or return undef;
    my %m;
    for my $c (@$data) {
        for my $a (@{ $c->{assets} || [] }) {
            my $pid = $a->{platform} // $c->{platform_id};
            my $fn  = $a->{filename}; next unless defined $pid && defined $fn && length $fn;
            (my $b = $fn) =~ s{^.*/}{};
            $m{$pid}{lc $b} = 1;
        }
    }
    return \%m;
}
sub real_game_files {              # files in Assets/<pid> that are actual games, not BIOS/support
    my ($dir, $pid, $support, $catsup) = @_;   # $support: installed-core map (exact names); $catsup: catalog map (lc)
    return () unless -d $dir;
    my @g;
    find({ wanted => sub {
        return unless -f $_;
        return if /^\./ || /\.json$/i || /bios/i || /\.(sav|srm|pal|brm|eep|sram)$/i;
        return if $support && $support->{$pid} && $support->{$pid}{$_};
        return if $catsup  && $catsup->{$pid}  && $catsup->{$pid}{lc $_};
        push @g, $_;
    }, no_chdir => 0 }, $dir);
    return @g;
}
sub sweep_orphans {                # remove platforms (json+image+Assets) that have no installed core and no real games
    my ($card, $support, $catsup) = @_;
    my %coreplat;
    for my $cn (dirlist_dirs("$card/Cores")) { $coreplat{$_} = 1 for core_platform_ids($card, $cn); }
    my %pids;                                          # consider every system named by a Platforms json OR an Assets folder
    for my $pf (dirlist_files("$card/Platforms", qr/\.json$/)) { (my $p = $pf) =~ s/\.json$//; $pids{$p} = 1; }
    $pids{$_} = 1 for dirlist_dirs("$card/Assets");
    my (@removed, @kept);
    for my $pid (sort keys %pids) {
        next if $coreplat{$pid};                       # a core still uses this system — leave it alone
        my @reals = real_game_files("$card/Assets/$pid", $pid, $support, $catsup);
        if (@reals) { push @kept, { id => $pid, games => scalar(@reals) }; next; }  # has real games — preserve
        unlink "$card/Platforms/$pid.json";
        unlink "$card/Platforms/_images/$pid.bin";
        system("rm", "-rf", "$card/Assets/$pid") if -d "$card/Assets/$pid";
        push @removed, $pid;
    }
    return (\@removed, \@kept);
}
sub api_coreuninstall {
    my ($id) = @_;
    my $card = card(); return { error => 'No card found.' } unless $card;
    return { error => 'Invalid core id.' } unless $id =~ /^[A-Za-z0-9_.\- ]+$/ && $id !~ /\.\./;
    return { error => 'That core is not installed.' } unless -d "$card/Cores/$id";
    my ($support) = core_files();                       # capture BIOS knowledge BEFORE removing the core
    my $catsup = catalog_support_map();
    remove_core_dir($card, $id) or return { error => "Couldn't remove the core files." };
    my ($removed) = sweep_orphans($card, $support, $catsup);
    return { ok => JSON::PP::true, id => $id, removedPlatforms => $removed };
}
sub api_coreessential {            # keep only cores whose platform has at least one installed game
    my $card = card(); return { error => 'No card found.' } unless $card;
    my ($support) = core_files();                       # full map while every core is still present
    my $catsup = catalog_support_map();
    my %hasgames;
    for my $pf (dirlist_files("$card/Platforms", qr/\.json$/)) {
        (my $pid = $pf) =~ s/\.json$//;
        $hasgames{$pid} = 1 if real_game_files("$card/Assets/$pid", $pid, $support, $catsup);
    }
    return { error => 'No installed games found — add games first, otherwise this would remove every core.' }
        unless %hasgames;
    my (@kept, @removedCores);
    for my $cn (dirlist_dirs("$card/Cores")) {
        my @pids = core_platform_ids($card, $cn);
        if (grep { $hasgames{$_} } @pids) { push @kept, $cn; next; }
        push @removedCores, $cn if remove_core_dir($card, $cn);
    }
    my ($removedPlatforms) = sweep_orphans($card, $support, $catsup);
    return { ok => JSON::PP::true, keptCount => scalar(@kept), kept => \@kept,
             removedCount => scalar(@removedCores), removedCores => \@removedCores,
             removedPlatforms => $removedPlatforms };
}
sub api_coresweep {                # clean up leftover BIOS/metadata from already-uninstalled cores
    my $card = card(); return { error => 'No card found.' } unless $card;
    my ($support) = core_files();
    my $catsup = catalog_support_map();
    my ($removed, $kept) = sweep_orphans($card, $support, $catsup);
    return { ok => JSON::PP::true, removed => $removed, removedCount => scalar(@$removed),
             kept => $kept, offline => ($catsup ? JSON::PP::false : JSON::PP::true) };
}

# ============================ helpers ============================
sub card {
    opendir(my $dh, '/Volumes') or return undef;
    my @vols = sort grep { !/^\./ } readdir $dh; closedir $dh;
    for my $name (@vols) {
        my $v = "/Volumes/$name"; next unless -d $v;
        return $v if -e "$v/Analogue_Pocket.json" || (-d "$v/Cores" && -d "$v/Platforms");
    }
    return undef;
}
sub candidates {
    my @c;
    opendir(my $dh, '/Volumes') or return \@c;
    my @vols = sort grep { !/^\./ } readdir $dh; closedir $dh;
    for my $name (@vols) {
        my $v = "/Volumes/$name"; next unless -d $v && -w $v;
        next if $name eq 'Macintosh HD';
        next if -e "$v/Analogue_Pocket.json" || (-d "$v/Cores" && -d "$v/Platforms");
        my ($u, $f, $t) = disk($v);
        push @c, { path => $v, name => $name, total => human($t), free => human($f) };
    }
    return \@c;
}
sub firmware {
    my ($card) = @_;
    my $j = read_json("$card/Analogue_Pocket.json") or return '';
    return $j->{firmware}{runtime}{name} // '';
}
sub sysname {
    my ($card, $pid) = @_;
    my $j = read_json("$card/Platforms/$pid.json");
    return $j && $j->{platform}{name} ? $j->{platform}{name} : $pid;
}
sub core_files {                   # scan all cores once: support-file names + missing-required counts per platform
    my $card = card(); return ({}, {}) unless $card;
    my ($coresd, $assets) = ("$card/Cores", "$card/Assets");
    my (%support, %missing);
    for my $cn (dirlist_dirs($coresd)) {
        my $cj = read_json("$coresd/$cn/core.json") or next;
        my $dj = read_json("$coresd/$cn/data.json") or next;
        my $pid = (($cj->{core}{metadata}{platform_ids} || [])->[0]) or next;
        for my $s (@{ $dj->{data}{data_slots} || [] }) {
            my $fn = $s->{filename};
            next unless defined $fn && length $fn;   # a fixed filename slot = BIOS/support file, not a game cartridge
            $support{$pid}{$fn} = 1;
            $missing{$pid}{$fn} = 1 if $s->{required} && ! -e "$assets/$pid/common/$fn";
        }
    }
    my %misscount; $misscount{$_} = scalar keys %{ $missing{$_} } for keys %missing;
    return (\%support, \%misscount);
}
sub scan_games {
    my ($dir, $exclude) = @_;
    $exclude ||= {};
    return (0, 0, []) unless -d $dir;
    my @g; my ($bytes, $n) = (0, 0);
    find({ wanted => sub {
        return unless -f $_;
        return if /^\./ || /\.json$/i || /bios/i || /\.(sav|srm|pal|brm|eep|sram)$/i;  # saves, palettes & BIOS aren't games
        return if $exclude->{$_};            # core-declared support/BIOS files aren't games
        my $s = -s $File::Find::name || 0;
        (my $rel = $File::Find::name) =~ s{^\Q$dir\E/?}{};
        push @g, { name => $_, rel => $rel, size => human($s) }; $bytes += $s; $n++;
    }, no_chdir => 0 }, $dir);
    @g = sort { lc($a->{name}) cmp lc($b->{name}) } @g;
    return ($n, $bytes, \@g);
}
sub build_extmap {
    my ($card) = @_;
    my $coresd = "$card/Cores";
    for my $cn (dirlist_dirs($coresd)) {
        my $cj = read_json("$coresd/$cn/core.json") or next;
        my $dj = read_json("$coresd/$cn/data.json") or next;
        my $pid = (($cj->{core}{metadata}{platform_ids} || [])->[0]) or next;
        for my $s (@{ $dj->{data}{data_slots} || [] }) {
            next unless $s->{extensions};
            for my $e (@{ $s->{extensions} }) {
                my $le = lc $e;
                push @{ $EXTMAP{$le} }, $pid unless grep { $_ eq $pid } @{ $EXTMAP{$le} || [] };
            }
        }
    }
    $EXTMAP_BUILT = 1;
}
sub pick_system {
    my ($ext, $cands) = @_;
    my $card = card();
    my @labels = map { sysname($card, $_) . "  [$_]" } @$cands;
    my $list = join(", ", map { "\"$_\"" } @labels);
    my $r = osa(qq{
try
  set chosen to choose from list {$list} with title "Pocket Library" with prompt "A .$ext file works on several systems. Which one?"
on error
  return ""
end try
if chosen is false then return ""
return item 1 of chosen
});
    $r //= ''; $r =~ s/\s+$//;
    return '' unless length $r;
    for my $i (0 .. $#labels) { return $cands->[$i] if $labels[$i] eq $r; }
    return '';
}
sub bucket {
    my ($c) = @_;
    return 'Handheld' if $c eq 'Handheld';
    return 'Console'  if $c eq 'Console';
    return 'Computer' if $c eq 'Computer';
    return 'Arcade'   if $c eq 'Arcade' || $c eq 'Arcade Multi';
    return 'Other';
}
sub read_json {
    my ($f) = @_;
    return undef unless -f $f;
    open my $fh, '<:raw', $f or return undef;
    local $/; my $txt = <$fh>; close $fh;
    my $d; eval { $d = $JSON->decode($txt); 1 } or return undef;
    return $d;
}
sub dirlist_files {
    my ($d, $re) = @_;
    opendir my $dh, $d or return ();
    my @f = grep { !/^\./ && (!$re || /$re/) && -f "$d/$_" } readdir $dh;
    closedir $dh; return @f;
}
sub dirlist_dirs {
    my ($d) = @_;
    opendir my $dh, $d or return ();
    my @f = grep { !/^\./ && -d "$d/$_" } readdir $dh;
    closedir $dh; return @f;
}
sub count_under {
    my ($dir, $re) = @_;
    return 0 unless -d $dir;
    my $n = 0;
    find(sub { $n++ if -f $_ && /$re/ }, $dir);
    return $n;
}
sub du_bytes {
    my ($p) = @_;
    my $out = `du -sk "$p" 2>/dev/null`;
    return ($out =~ /^(\d+)/) ? $1 * 1024 : 0;
}
sub disk {
    my ($p) = @_;
    my @l = `df -k "$p" 2>/dev/null`;
    return (0,0,0) unless @l >= 2;
    my @f = split /\s+/, ($l[1] =~ s/^\s+//r);
    return (0,0,0) unless @f >= 4;
    my ($total, $used, $avail) = ($f[1] * 1024, $f[2] * 1024, $f[3] * 1024);
    return ($used, $avail, $total);
}
sub human {
    my ($b) = @_; $b ||= 0;
    my @u = qw(B KB MB GB TB);
    my $i = 0;
    while ($b >= 1024 && $i < $#u) { $b /= 1024; $i++; }
    return $i == 0 ? "$b B" : sprintf("%.1f %s", $b, $u[$i]);
}
sub osa {
    my ($script) = @_;
    my $tmp = "/tmp/pl_${$}_" . int(rand(1e6)) . ".applescript";
    open my $fh, '>', $tmp or return '';
    print $fh $script; close $fh;
    my $out = `osascript "$tmp" 2>/dev/null`;
    unlink $tmp;
    return $out;
}
sub parse_qs {
    my ($qs) = @_; my %h;
    for my $pair (split /&/, $qs // '') {
        my ($k, $v) = split /=/, $pair, 2;
        next unless defined $k;
        $h{urldecode($k)} = defined $v ? urldecode($v) : '';
    }
    return %h;
}
sub urldecode {
    my ($s) = @_; return '' unless defined $s;
    $s =~ tr/+/ /;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return $s;
}
sub tonum {                        # data.json sizes may be decimal (2304) or hex ("0x40000")
    my ($v) = @_;
    return 0 unless defined $v;
    return hex($v) if $v =~ /^\s*0x[0-9a-fA-F]+\s*$/;
    return $1      if $v =~ /^\s*(\d+)\s*$/;
    return 0;
}
sub shq { my ($s) = @_; $s =~ s/'/'\\''/g; return "'$s'"; }
sub gen_token { my @c = ('a'..'z','A'..'Z','0'..'9'); return join '', map { $c[int rand @c] } 1..24; }

# ============================ the web app (UI) ============================
sub page {
    my $html = <<'HTMLPAGE';
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Pocket Library</title>
<style>
:root{
--bg:#0f0e0c;--side:#0b0a08;--panel:#16130f;--panel2:#1d1813;--line:#272219;
--txt:#ebdbb2;--bright:#fbf1c7;--dim:#8a7e6d;--accent:#d8a657;--accent2:#e3b76b;
--soft:#2a2114;--red:#ea6962;--green:#a9b665;
--grn:#a9b665;--amber:#d8a657;--blue:#d8a657}
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",Helvetica,Arial,sans-serif;
background:var(--bg);color:var(--txt);display:flex;height:100vh;overflow:hidden;font-size:14px;-webkit-font-smoothing:antialiased}
/* sidebar */
.side{width:204px;min-width:204px;background:var(--side);display:flex;flex-direction:column;padding:22px 0}
.brand{padding:0 20px 22px;display:flex;align-items:center;gap:9px;font-weight:600;font-size:15px;letter-spacing:.2px;color:var(--bright)}
.brand .dot{width:8px;height:8px;border-radius:50%;background:var(--accent)}
.nav{flex:1;overflow:auto;padding:4px 12px}
.nav a{display:flex;align-items:center;gap:10px;padding:9px 13px;border-radius:8px;color:var(--dim);
cursor:pointer;font-weight:500;margin-bottom:1px;user-select:none;transition:.12s}
.nav a .ic{display:none}
.nav a:hover{color:var(--txt)}
.nav a.on{background:var(--soft);color:var(--accent)}
.nav a .badge{margin-left:auto;color:var(--dim);font-size:11px;font-weight:600}
.nav a.on .badge{color:var(--accent)}
.sidefoot{padding:16px 20px 0;border-top:1px solid var(--line);margin:8px 12px 0;color:var(--dim);font-size:12px;line-height:1.6}
.sidefoot b{color:var(--txt);font-weight:600}
/* main */
.main{flex:1;display:flex;flex-direction:column;overflow:hidden}
.top{padding:24px 32px 20px;border-bottom:1px solid var(--line);
display:flex;justify-content:space-between;align-items:flex-start;gap:16px}
.topbtns{display:flex;gap:8px;flex-shrink:0}
.top h1{font-size:22px;font-weight:600;letter-spacing:.2px;color:var(--bright)}
.top .sub{color:var(--dim);margin-top:4px;font-size:13px}
.content{flex:1;overflow:auto;padding:26px 32px 70px}
/* controls */
.row{display:flex;gap:9px;align-items:center;flex-wrap:wrap;margin-bottom:22px}
input[type=search]{flex:1;min-width:200px;background:var(--panel2);border:1px solid transparent;
color:var(--txt);padding:10px 13px;border-radius:8px;font-size:14px;outline:none}
input[type=search]::placeholder{color:var(--dim)}
input[type=search]:focus{border-color:var(--accent)}
.chip{background:transparent;border:1px solid var(--line);color:var(--dim);padding:7px 14px;
border-radius:999px;cursor:pointer;font-size:13px;user-select:none;white-space:nowrap;transition:.12s}
.chip:hover{color:var(--txt)}
.chip.on{background:var(--soft);border-color:transparent;color:var(--accent)}
.toggle{color:var(--dim);font-size:13px;display:flex;align-items:center;gap:7px;cursor:pointer}
.btn{background:var(--accent);color:#0f0e0c;border:none;padding:10px 17px;border-radius:8px;
font-size:14px;font-weight:600;cursor:pointer;transition:.12s}
.btn:hover{background:var(--accent2)}
.btn:disabled{opacity:.55;cursor:default}
.btn.ghost{background:transparent;border:1px solid var(--line);color:var(--txt);font-weight:500}
.btn.ghost:hover{background:var(--panel2);border-color:var(--panel2)}
.btn.danger{background:transparent;border:1px solid #5a2f2c;color:var(--red);font-weight:500}
.btn.danger:hover{background:rgba(234,105,98,.08)}
/* grid + cards */
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:12px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:16px}
.card.empty{opacity:.4}
.card .h{display:flex;justify-content:space-between;align-items:baseline;gap:8px}
.card .nm{font-weight:600;font-size:15px;color:var(--bright)}
.card .meta{color:var(--dim);font-size:12px;margin-top:4px}
.tag{font-size:11px;font-weight:600;padding:2px 9px;border-radius:999px;white-space:nowrap}
.tag.has{background:var(--soft);color:var(--accent)}
.tag.no{color:var(--dim);border:1px solid var(--line)}
.warn{margin-top:10px;font-size:12px;color:var(--accent);background:var(--soft);padding:7px 10px;border-radius:7px;line-height:1.45}
ul.games{list-style:none;margin-top:12px;max-height:155px;overflow:auto;border-top:1px solid var(--line)}
ul.games li{font-size:12.5px;color:var(--txt);padding:7px 2px;border-bottom:1px solid var(--line);
white-space:nowrap;overflow:hidden;text-overflow:ellipsis;cursor:pointer}
ul.games li:hover{color:var(--accent)}
.muted{color:var(--dim);font-size:12px;margin-top:9px}
/* game-centric grid */
.sys-head{display:flex;align-items:baseline;justify-content:space-between;gap:12px;flex-wrap:wrap;margin:4px 0 14px}
.sys-head .sn{font-size:15px;font-weight:600;color:var(--bright)}
.sys-head .sm{font-size:12px;color:var(--dim)}
.game-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(148px,1fr));gap:18px;margin-bottom:30px}
.game-card{cursor:pointer}
.game-card .cover{position:relative;width:100%;aspect-ratio:3/4;background:var(--panel2);border:1px solid var(--line);
border-radius:10px;overflow:hidden;display:flex;align-items:center;justify-content:center;transition:.12s}
.game-card:hover .cover{border-color:var(--accent);transform:translateY(-3px);box-shadow:0 10px 26px rgba(0,0,0,.5)}
.game-card .cover img{width:100%;height:100%;object-fit:contain;display:block}
.game-card .cover .ph{padding:12px 10px;font-size:11.5px;color:var(--dim);text-align:center;line-height:1.5;
display:-webkit-box;-webkit-line-clamp:6;-webkit-box-orient:vertical;overflow:hidden}
.game-card .gt{margin-top:9px;font-size:13px;font-weight:600;color:var(--txt);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.game-card:hover .gt{color:var(--accent)}
.game-card .gs{font-size:11.5px;color:var(--dim);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:1px}
.art.pasteable{cursor:pointer}
.art .pastehint{display:block;margin-top:9px;font-size:11px;color:var(--accent);opacity:.85}
/* generic */
.section-title{font-size:12px;text-transform:uppercase;letter-spacing:1.2px;color:var(--dim);
border-bottom:1px solid var(--line);padding-bottom:10px;margin:0 0 16px}
.panelbox{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:22px;margin-bottom:14px}
.panelbox.flush{padding:6px 4px}
.panelbox h3{font-size:16px;font-weight:600;margin-bottom:7px;color:var(--bright)}
.panelbox p{color:var(--dim);line-height:1.6;margin-bottom:16px;max-width:70ch}
.kv{display:flex;gap:26px;flex-wrap:wrap;margin:6px 0 16px}
.kv .k{color:var(--dim);font-size:12px}.kv .v{font-size:22px;font-weight:600}
.bar{height:8px;background:var(--panel2);border-radius:99px;overflow:hidden}
.bar > i{display:block;height:100%;background:var(--accent)}
table{width:100%;border-collapse:collapse}
th,td{text-align:left;padding:11px 14px;border-bottom:1px solid var(--line);font-size:13px}
tr:last-child td{border-bottom:none}
th{color:var(--dim);font-weight:500;text-transform:uppercase;font-size:11px;letter-spacing:.6px}
.pill{font-size:11px;font-weight:600;padding:3px 10px;border-radius:999px}
.pill.ok{background:rgba(169,182,101,.14);color:var(--green)}
.pill.bad{background:rgba(234,105,98,.14);color:var(--red)}
.pill.dim{background:var(--panel2);color:var(--dim)}
.gallery{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:10px}
.gallery img{width:100%;border-radius:8px;border:1px solid var(--line);background:#000;image-rendering:pixelated}
.emptystate{text-align:center;color:var(--dim);padding:64px 20px;line-height:1.6}
.emptystate .big{font-size:34px;margin-bottom:14px;color:var(--accent)}
.hidden{display:none!important}
.toast{position:fixed;bottom:24px;left:50%;transform:translateX(-50%);background:#080705;
border:1px solid var(--line);color:var(--txt);padding:12px 20px;border-radius:9px;font-size:14px;
box-shadow:0 10px 40px rgba(0,0,0,.6);opacity:0;transition:.25s;pointer-events:none;z-index:50}
.toast.show{opacity:1;bottom:32px}
.spin{display:inline-block;width:13px;height:13px;border:2px solid var(--line);
border-top-color:var(--accent);border-radius:50%;animation:s .7s linear infinite;vertical-align:-2px;margin-right:7px}
@keyframes s{to{transform:rotate(360deg)}}
.cardlink{color:var(--accent);cursor:pointer;text-decoration:none}.cardlink:hover{text-decoration:underline}
.modal-bg{position:fixed;inset:0;background:rgba(0,0,0,.62);display:flex;align-items:center;justify-content:center;z-index:60;padding:30px}
.modal{background:var(--panel);border:1px solid var(--line);border-radius:13px;max-width:540px;width:100%;overflow:hidden;box-shadow:0 20px 60px rgba(0,0,0,.6)}
.modal .art{height:220px;background:var(--panel2);display:flex;align-items:center;justify-content:center;border-bottom:1px solid var(--line);position:relative;overflow:hidden}
.modal .art img{height:100%;width:100%;object-fit:contain}
.modal .art .ph{color:var(--dim);text-align:center;font-size:13px;line-height:1.7;padding:0 20px}
.modal .art .x{position:absolute;top:11px;right:13px;background:rgba(0,0,0,.5);color:#fff;border-radius:50%;width:27px;height:27px;display:flex;align-items:center;justify-content:center;cursor:pointer;font-size:12px}
.modal .body{padding:24px}
.modal h2{font-size:20px;color:var(--bright);margin-bottom:3px;word-break:break-word}
.modal .sub{color:var(--dim);font-size:13px;margin-bottom:20px}
.field{display:flex;gap:8px;margin-bottom:20px}
.field input{flex:1;background:var(--panel2);border:1px solid transparent;color:var(--txt);padding:9px 12px;border-radius:8px;font-size:14px;outline:none}
.field input:focus{border-color:var(--accent)}
.kvs{display:grid;grid-template-columns:auto 1fr;gap:9px 18px;font-size:13px;margin-bottom:22px}
.kvs .k{color:var(--dim)}.kvs .v{color:var(--txt);word-break:break-all}
.modal .actions{display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap}
</style></head><body>

<div class="side">
  <div class="brand"><span class="dot"></span> Pocket Library</div>
  <div class="nav" id="nav">
    <a data-tab="library" class="on"><span class="ic">🎮</span> Games <span class="badge" id="b-games">0</span></a>
    <a data-tab="add"><span class="ic">➕</span> Add Games</a>
    <a data-tab="required"><span class="ic">🧩</span> Missing Files <span class="badge hidden" id="b-missing">0</span></a>
    <a data-tab="saves"><span class="ic">💾</span> Saves <span class="badge" id="b-saves">0</span></a>
    <a data-tab="screens"><span class="ic">📸</span> Screenshots <span class="badge" id="b-shots">0</span></a>
    <a data-tab="cores"><span class="ic">⚙️</span> Cores <span class="badge" id="b-cores">0</span></a>
    <a data-tab="storage"><span class="ic">📊</span> Storage</a>
    <a data-tab="maint"><span class="ic">🧹</span> Maintenance</a>
  </div>
  <div class="sidefoot" id="sidefoot">Looking for card…</div>
</div>

<div class="main">
  <div class="top">
    <div><h1 id="title">Games</h1><div class="sub" id="subtitle">Loading your Pocket card…</div></div>
    <div class="topbtns">
      <button class="btn ghost" onclick="ejectCard()" title="Safely eject the card">⏏ Eject</button>
      <button class="btn ghost" onclick="quitApp()" title="Quit — stops the app">⏻ Quit</button>
    </div>
  </div>
  <div class="content" id="content"></div>
</div>
<div class="toast" id="toast"></div>

<script>
const T="__TOKEN__";
let STATE=null, REQ=null;
const $=s=>document.querySelector(s);
const el=(h)=>{const d=document.createElement('div');d.innerHTML=h.trim();return d.firstChild;};
const esc=s=>(s==null?'':String(s)).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
function toast(msg,ms=2600){const t=$('#toast');t.innerHTML=msg;t.classList.add('show');clearTimeout(t._t);t._t=setTimeout(()=>t.classList.remove('show'),ms);}
async function api(ep,extra=''){const r=await fetch('/api/'+ep+'?t='+T+extra);return r.json();}
function openFolder(k){api('reveal','&key='+k);}
function openUrl(u){api('openurl','&url='+encodeURIComponent(u));}
function quitApp(){fetch('/quit?t='+T);document.body.innerHTML='<div class="emptystate" style="margin:auto"><div class="big">👋</div>Pocket Library closed.<br>You can close this tab.</div>';}
function ejectCard(){api('eject').then(r=>{if(r.error){toast('⚠️ '+r.error);return;}document.body.innerHTML='<div class="emptystate" style="margin:auto"><div class="big">⏏</div><b>Card ejected safely.</b><br>Remove it now — or reinsert and <span class="cardlink" onclick="location.reload()">reload</span>.</div>';});}
async function setupCard(vol){toast('<span class="spin"></span>Setting up…');const r=await api('setup','&vol='+encodeURIComponent(vol));if(r.error){toast('⚠️ '+r.error);return;}toast('✓ Card is ready');boot();}

/* ---------- game detail modal ---------- */
let MODAL=null;
function closeModal(){if(MODAL){MODAL.remove();MODAL=null;}}
document.addEventListener('keydown',e=>{if(e.key==='Escape')closeModal();});
/* paste custom box art: click the art (Clipboard API) or press Cmd/Ctrl+V */
async function pasteArt(){
  if(!MODAL)return;
  try{
    const items=await navigator.clipboard.read();
    for(const it of items){
      const type=it.types.find(t=>t.startsWith('image/'));
      if(type){const blob=await it.getType(type);return uploadArt(MODAL.dataset.s,MODAL.dataset.f,blob);}
    }
    toast('No image in the clipboard. Copy an image first, then click again — or press ⌘V.');
  }catch(e){ toast('Press ⌘V to paste your copied image here.'); }
}
document.addEventListener('paste',e=>{
  if(!MODAL)return;
  const items=(e.clipboardData&&e.clipboardData.items)||[];
  for(const it of items){
    if(it.type&&it.type.startsWith('image/')){
      const blob=it.getAsFile();
      if(blob){e.preventDefault();uploadArt(MODAL.dataset.s,MODAL.dataset.f,blob);return;}
    }
  }
});
async function uploadArt(sys,file,blob){
  if(!blob)return;
  if(blob.size>25e6){toast('That image is too large (max 25 MB).');return;}
  toast('<span class="spin"></span>Saving artwork…');
  try{
    const r=await fetch('/api/setart?t='+T+'&system='+encodeURIComponent(sys)+'&file='+encodeURIComponent(file),
      {method:'POST',headers:{'Content-Type':blob.type||'image/png'},body:blob});
    const j=await r.json();
    if(j.error){toast('⚠️ '+j.error);return;}
    toast('✓ Artwork saved');
    const bust='/art?t='+T+'&system='+encodeURIComponent(sys)+'&file='+encodeURIComponent(file)+'&v='+Date.now();
    const img=MODAL&&MODAL.querySelector('#artimg');
    if(img){img.style.display='block';img.src=bust;}
    if(curTab==='library'&&STATE){drawGrid();}   // refresh the cover behind the modal
  }catch(e){ toast('⚠️ Could not save the artwork.'); }
}
function openGame(node){
  const sys=node.dataset.s, rel=node.dataset.r, name=node.dataset.f;
  const system=(STATE.systems||[]).find(x=>x.id===sys)||{};
  const game=(system.games||[]).find(g=>g.rel===rel)||{name:name,size:''};
  const title=name.replace(/\.[^.]+$/,'');
  const artUrl='/art?t='+T+'&system='+encodeURIComponent(sys)+'&file='+encodeURIComponent(name);
  closeModal();
  const bg=document.createElement('div');
  bg.className='modal-bg';bg.dataset.s=sys;bg.dataset.r=rel;bg.dataset.f=name;
  bg.onclick=function(e){if(e.target===bg)closeModal();};
  bg.innerHTML=`<div class="modal">
    <div class="art pasteable" id="artbox" onclick="pasteArt()" title="Click and paste an image to set custom box art">
      <div class="ph" id="artph">No artwork found<br><span style="font-size:11px">${esc(system.name||sys)}</span>
        <span class="pastehint">Click here &amp; paste an image (⌘V) to set box art</span></div>
      <img id="artimg" alt="" src="${artUrl}"
        onload="document.getElementById('artph').style.display='none';this.style.display='block'"
        onerror="this.style.display='none';document.getElementById('artph').style.display='block'">
      <div class="x" onclick="event.stopPropagation();closeModal()">✕</div>
    </div>
    <div class="body">
      <h2>${esc(title)}</h2>
      <div class="sub">${esc(system.name||sys)}${system.year?' · '+esc(system.year):''}</div>
      <div class="field">
        <input id="renameInput" value="${esc(name)}" spellcheck="false" onkeydown="if(event.key==='Enter')saveRename()">
        <button class="btn" onclick="saveRename()">Save</button>
      </div>
      <div class="kvs">
        <div class="k">System</div><div class="v">${esc(system.name||sys)} (${esc(sys)})</div>
        <div class="k">Size</div><div class="v">${esc(game.size||'')}</div>
        <div class="k">Location</div><div class="v">Assets/${esc(sys)}/${esc(rel)}</div>
      </div>
      <div class="actions">
        <button class="btn ghost" onclick="revealGame()">Show in Finder</button>
        <button class="btn danger" onclick="delGame()">Delete</button>
        <button class="btn ghost" onclick="closeModal()">Close</button>
      </div>
    </div></div>`;
  document.body.appendChild(bg);MODAL=bg;
}
async function saveRename(){
  const nv=document.getElementById('renameInput').value.trim();
  if(!nv){toast('Name cannot be empty');return;}
  if(nv===MODAL.dataset.f){closeModal();return;}
  const r=await api('rename','&system='+encodeURIComponent(MODAL.dataset.s)+'&rel='+encodeURIComponent(MODAL.dataset.r)+'&new='+encodeURIComponent(nv));
  if(r.error){toast('⚠️ '+r.error);return;}
  closeModal();toast('Renamed to '+nv);STATE=await api('state');go('library');
}
async function delGame(){
  if(!confirm('Delete "'+MODAL.dataset.f+'" from the card? This cannot be undone.'))return;
  const r=await api('delete','&system='+encodeURIComponent(MODAL.dataset.s)+'&rel='+encodeURIComponent(MODAL.dataset.r));
  if(r.error){toast('⚠️ '+r.error);return;}
  closeModal();toast('Deleted');STATE=await api('state');go('library');
}
async function revealGame(){await api('revealfile','&system='+encodeURIComponent(MODAL.dataset.s)+'&rel='+encodeURIComponent(MODAL.dataset.r));}

const TABS={
 library:{title:'Games',sub:'Every game on your card, grouped by system.'},
 add:{title:'Add Games',sub:'Copy ROMs onto your card — sorted into the right system automatically.'},
 required:{title:'Missing Files',sub:'BIOS / support files some systems need before games will run.'},
 saves:{title:'Saves',sub:'Your in-game save files — back them up so you never lose progress.'},
 screens:{title:'Screenshots',sub:'Photos you captured on your Pocket.'},
 cores:{title:'Cores',sub:'The emulator systems installed on your card.'},
 storage:{title:'Storage',sub:'What is taking up space on the card.'},
 maint:{title:'Maintenance',sub:'Tidy up the card or start fresh.'},
};
let curTab='library', q='', cat='all', showEmpty=false;

document.getElementById('nav').addEventListener('click',e=>{
  const a=e.target.closest('a[data-tab]'); if(!a)return;
  document.querySelectorAll('#nav a').forEach(x=>x.classList.remove('on'));
  a.classList.add('on'); go(a.dataset.tab);
});
function go(tab){
  curTab=tab; $('#title').textContent=TABS[tab].title; $('#subtitle').textContent=TABS[tab].sub;
  const c=$('#content'); c.innerHTML='<div class="muted"><span class="spin"></span>Loading…</div>';
  ({library:renderLibrary,add:renderAdd,required:renderRequired,saves:renderSaves,
    screens:renderScreens,cores:renderCores,storage:renderStorage,maint:renderMaint}[tab])();
}

async function boot(){
  STATE=await api('state');
  if(!STATE.card){
    $('#title').textContent='Set up your card';
    $('#subtitle').textContent='No configured Analogue Pocket card detected yet.';
    $('#sidefoot').innerHTML='⚠️ No card detected';
    const cand=STATE.setupCandidates||[];
    let h=`<div class="panelbox"><h3>No Pocket card detected</h3>
      <p>If your card is plugged in but blank (no cores installed yet), choose it below and Pocket
         Library will create the standard Analogue Pocket folders for you. Otherwise insert your card
         and <span class="cardlink" onclick="boot()">retry</span>.</p></div>`;
    if(cand.length){
      h+=cand.map(c=>`<div class="panelbox" style="display:flex;justify-content:space-between;align-items:center">
        <div><b>${esc(c.name)}</b><div class="muted" style="margin:0">${c.free} free of ${c.total}</div></div>
        <button class="btn" onclick="setupCard('${esc(c.path)}')">Set up this card</button></div>`).join('');
    }else{
      h+=`<div class="emptystate"><div class="big">🪧</div>Insert your micro SD card, then <span class="cardlink" onclick="boot()">retry</span>.</div>`;
    }
    $('#content').innerHTML=h;
    return;
  }
  const c=STATE.card,t=STATE.totals;
  $('#sidefoot').innerHTML=`<b>${esc(c.volume)}</b><br>${c.free} free of ${c.total}<br>Firmware ${esc(c.firmware||'?')}`;
  $('#b-games').textContent=t.games; $('#b-saves').textContent=t.saves;
  $('#b-shots').textContent=t.screenshots; $('#b-cores').textContent=t.cores;
  api('required').then(r=>{const b=$('#b-missing');if(r.missing>0){b.textContent=r.missing;b.classList.remove('hidden');}});
  go(curTab);
}

/* ---------- Games ---------- */
function renderLibrary(){
  const sys=STATE.systems, t=STATE.totals;
  if(!sys.length){$('#content').innerHTML=`<div class="emptystate"><div class="big">🧩</div>
    <b>No systems installed yet.</b><br>Your card is set up, but has no cores.<br>
    Add cores with <span class="cardlink" onclick="openUrl('https://github.com/neil-morrison44/pocket-sync')">Pocket Sync</span>,
    then they'll show up here.</div>`;return;}
  const cats=['all','Handheld','Console','Arcade','Computer'];
  const label={all:'All',Handheld:'Handhelds',Console:'Consoles',Arcade:'Arcade',Computer:'Computer'};
  let h=`<div class="row">
    <input type="search" id="q" placeholder="Search games or systems…" value="${esc(q)}">
    ${cats.map(k=>`<span class="chip ${cat===k?'on':''}" data-c="${k}">${label[k]}</span>`).join('')}
    <label class="toggle"><input type="checkbox" id="se" ${showEmpty?'checked':''}> show empty systems</label>
  </div><div id="grid"></div>`;
  $('#content').innerHTML=h;
  $('#q').addEventListener('input',e=>{q=e.target.value;drawGrid();});
  $('#content').querySelectorAll('.chip').forEach(ch=>ch.onclick=()=>{cat=ch.dataset.c;renderLibrary();});
  $('#se').addEventListener('change',e=>{showEmpty=e.target.checked;drawGrid();});
  drawGrid();
}
function drawGrid(){
  const ql=q.trim().toLowerCase();
  const order=['Handheld','Console','Arcade','Computer','Other'];
  const secLabel={Handheld:'Handhelds',Console:'Consoles',Arcade:'Arcade',Computer:'Computer',Other:'Other'};
  let sys=STATE.systems.filter(s=>(cat==='all'||s.category===cat));
  let out='';
  for(const b of order){
    let list=sys.filter(s=>s.category===b).filter(s=>{
      if(!showEmpty && s.count===0) return false;
      if(!ql) return true;
      if((s.name+' '+s.id).toLowerCase().includes(ql)) return true;
      return s.games.some(g=>g.name.toLowerCase().includes(ql));
    });
    if(!list.length) continue;
    list.sort((a,z)=>z.count-a.count||a.name.localeCompare(z.name));
    const totalGames=list.reduce((n,s)=>n+s.count,0);
    out+=`<div class="section-title">${secLabel[b]} &nbsp;·&nbsp; ${totalGames} game${totalGames===1?'':'s'}</div>`;
    for(const s of list){
      let games=s.games;
      if(ql && !(s.name+' '+s.id).toLowerCase().includes(ql)) games=games.filter(g=>g.name.toLowerCase().includes(ql));
      const meta=[s.manufacturer,s.year,s.id].filter(Boolean).join(' · ');
      out+=`<div class="sys-head"><span class="sn">${esc(s.name)}</span>
        <span class="sm">${esc(meta)} &nbsp;·&nbsp; ${s.count} game${s.count===1?'':'s'}${s.count>0?' · '+esc(s.size):''}</span></div>`;
      if(s.missingFiles>0) out+=`<div class="warn" style="margin:-6px 0 14px">needs ${s.missingFiles} support file${s.missingFiles>1?'s':''} — see Missing Files</div>`;
      if(games.length) out+='<div class="game-grid">'+games.map(g=>gameCardHTML(s,g)).join('')+'</div>';
      else out+=`<div class="muted" style="margin:-6px 0 26px">no games yet · drop ${esc(s.id)} ROMs here</div>`;
    }
  }
  $('#grid').innerHTML=out||'<div class="emptystate"><div class="big">🔍</div>Nothing matches.</div>';
}
function gameCardHTML(s,g){
  const title=g.name.replace(/\.[^.]+$/,'');
  const art='/art?t='+T+'&system='+encodeURIComponent(s.id)+'&file='+encodeURIComponent(g.name);
  return `<div class="game-card" data-s="${esc(s.id)}" data-r="${esc(g.rel)}" data-f="${esc(g.name)}" onclick="openGame(this)" title="${esc(title)}">
    <div class="cover"><div class="ph">${esc(title)}</div><img loading="lazy" alt="" src="${art}"
      onload="this.previousElementSibling.style.display='none'" onerror="this.style.display='none'"></div>
    <div class="gt">${esc(title)}</div><div class="gs">${esc(s.name)} · ${g.size}</div></div>`;
}

/* ---------- Add Games ---------- */
function renderAdd(){
  $('#content').innerHTML=`<div class="panelbox">
    <h3>Add games to your card</h3>
    <p>Click below and choose one or more ROM files. Pocket Library reads each file's type and
       drops it into the correct system folder automatically — no need to know where things go.</p>
    <button class="btn" id="pick">＋ Choose game files…</button>
    <div id="addres" style="margin-top:18px"></div></div>
    <div class="panelbox"><h3>Supported types</h3>
    <p>Game Boy (.gb), Game Boy Color (.gbc), Game Boy Advance (.gba), NES (.nes), SNES (.sfc/.smc),
       Genesis (.md/.gen), Master System (.sms), Game Gear (.gg), PC Engine (.pce), and many arcade formats.
       If a file works on more than one system, you'll be asked which one.</p></div>`;
  $('#pick').onclick=async()=>{
    const b=$('#pick');b.disabled=true;b.innerHTML='<span class="spin"></span>Pick files in the dialog…';
    const r=await api('add');
    b.disabled=false;b.textContent='＋ Choose game files…';
    if(r.error){toast('⚠️ '+r.error);return;}
    if(r.cancelled){return;}
    let h='';
    if(r.added&&r.added.length){
      h+=`<div class="warn" style="color:var(--green);background:rgba(169,182,101,.12);border-color:transparent">✓ Added ${r.added.length} game(s):</div>`;
      h+='<ul class="games" style="max-height:none">'+r.added.map(a=>`<li>${esc(a.name)} → <b>${esc(a.systemName)}</b>${a.needsCore?' <span style="color:var(--accent)">· no core yet</span>':''}</li>`).join('')+'</ul>';
    }
    const needs=[...new Set((r.added||[]).filter(a=>a.needsCore).map(a=>a.needsCore))];
    if(needs.length){
      h+=`<div class="warn" style="margin-top:14px">⚠️ ${needs.length===1?'This system has':'These systems have'} no core installed yet, so the game${needs.length===1?'':'s'} won't run on your Pocket until you add one:</div>`;
      h+='<div id="needcores" style="margin-top:10px;display:flex;flex-direction:column;gap:8px">'+needs.map(pid=>
        `<div data-pid="${esc(pid)}" style="display:flex;align-items:center;gap:10px"><b>${esc(pid)}</b>
          <button class="btn" onclick="installCoreFor('${esc(pid)}',this)">Install a core for ${esc(pid)}</button></div>`).join('')+'</div>';
    }
    if(r.skipped&&r.skipped.length){
      h+=`<div class="warn" style="margin-top:12px">Skipped ${r.skipped.length}:</div>`;
      h+='<ul class="games" style="max-height:none">'+r.skipped.map(a=>`<li>${esc(a.name)} — ${esc(a.reason)}</li>`).join('')+'</ul>';
    }
    $('#addres').innerHTML=h;
    if(r.added&&r.added.length){toast('✓ '+r.added.length+' game(s) added');STATE=await api('state');$('#b-games').textContent=STATE.totals.games;}
  };
}
async function installCoreFor(pid,btn){
  btn.disabled=true;btn.innerHTML='<span class="spin"></span>Finding a core…';
  if(!CATALOG){const r=await api('catalog');if(r.error){toast('⚠️ '+r.error);btn.disabled=false;btn.textContent='Install a core for '+pid;return;}CATALOG=r.items;}
  const opts=CATALOG.filter(c=>c.platform===pid&&!c.installed);
  if(!opts.length){toast('No core for "'+pid+'" found in the catalog.');btn.disabled=false;btn.textContent='Install a core for '+pid;return;}
  const pick=opts[0];
  btn.innerHTML='<span class="spin"></span>Installing '+esc(pick.name)+'…';
  const r=await api('coreinstall','&id='+encodeURIComponent(pick.id));
  if(r.error){toast('⚠️ '+r.error);btn.disabled=false;btn.textContent='Install a core for '+pid;return;}
  const it=CATALOG.find(c=>c.id===pick.id);if(it)it.installed=true;
  STATE=await api('state');$('#b-cores').textContent=STATE.totals.cores;$('#b-games').textContent=STATE.totals.games;
  toast('✓ Installed '+esc(pick.name)+(opts.length>1?' · more options in Cores → Browse':''));
  btn.outerHTML='<span class="pill ok">✓ '+esc(pick.name)+' installed</span>';
}

/* ---------- Missing Files ---------- */
async function renderRequired(){
  const r=await api('required'); REQ=r;
  if(!r.items.length){$('#content').innerHTML='<div class="emptystate"><div class="big">✓</div>No support files required by your cores.</div>';return;}
  let rows=r.items.map((i,ix)=>`<tr id="row_${ix}"><td><b>${esc(i.system)}</b></td><td>${esc(i.file)}</td><td>${esc(i.label)}</td>
    <td id="st_${ix}">${i.present?'<span class="pill ok">present</span>':'<span class="pill bad">missing</span>'}</td></tr>`).join('');
  const action = r.missing>0
    ? `<button class="btn" id="fetchBtn" onclick="fetchMissing()">Fetch ${r.missing} missing file${r.missing===1?'':'s'}</button>`
    : `<span class="pill ok">All required files present</span>`;
  $('#content').innerHTML=`
   <div class="panelbox"><h3>${r.missing} missing of ${r.total} required files</h3>
   <p>Some systems need a small BIOS / boot file before games will run. Fetch downloads the ones it can
      find from the community <span class="cardlink" onclick="openUrl('https://archive.org/details/openFPGA-Files')">openFPGA-Files</span>
      archive (the same source Pocket Sync uses) and verifies each file's size before installing it.</p>
   <div id="fetchbar">${action}</div></div>
   <div class="panelbox flush"><table><thead><tr><th>System</th><th>File</th><th>Type</th><th>Status</th></tr></thead><tbody>${rows}</tbody></table></div>`;
}
async function fetchMissing(){
  const targets=REQ.items.map((it,ix)=>({it,ix})).filter(x=>!x.it.present);
  if(!targets.length)return;
  const btn=$('#fetchBtn'); btn.disabled=true;
  let ok=0,nf=0,fail=0,done=0;
  for(const {it,ix} of targets){
    const cell=document.getElementById('st_'+ix);
    if(cell)cell.innerHTML='<span class="spin"></span>';
    let res; try{res=await api('fetchone','&system='+encodeURIComponent(it.system)+'&file='+encodeURIComponent(it.file));}catch(e){res={failed:true};}
    done++;
    if(res.ok){ok++;if(cell)cell.innerHTML='<span class="pill ok">fetched</span>';}
    else if(res.notfound){nf++;if(cell)cell.innerHTML='<span class="pill dim">not in archive</span>';}
    else{fail++;if(cell)cell.innerHTML='<span class="pill bad" title="'+esc(res.reason||'')+'">failed</span>';}
    btn.innerHTML=`<span class="spin"></span>Fetching ${done}/${targets.length}`;
  }
  btn.disabled=false;
  $('#fetchbar').innerHTML=`<span class="pill ok">${ok} fetched</span>${nf?` <span class="pill dim">${nf} not in archive</span>`:''}${fail?` <span class="pill bad">${fail} failed</span>`:''}`;
  toast(`Fetched ${ok} file${ok===1?'':'s'}`+(nf?` · ${nf} not in archive`:'')+(fail?` · ${fail} failed`:''));
  STATE=await api('state');
  api('required').then(rr=>{const b=$('#b-missing');if(rr.missing>0){b.textContent=rr.missing;b.classList.remove('hidden');}else{b.classList.add('hidden');}});
}

/* ---------- Saves ---------- */
function renderSaves(){
  const n=STATE.totals.saves;
  $('#content').innerHTML=`<div class="panelbox"><h3>${n} save file${n===1?'':'s'} on this card</h3>
    <p>These hold your in-game progress. Backing up copies them to your Desktop with today's date,
       so a card wipe or failure never loses your saves.</p>
    <button class="btn" id="bk" ${n?'':'disabled style=opacity:.5'}>💾 Back up saves to Desktop</button>
    <button class="btn ghost" onclick="openFolder('saves')">Open saves folder</button>
    <div id="bkres" style="margin-top:16px"></div></div>`;
  const b=$('#bk'); if(b&&n) b.onclick=async()=>{
    b.disabled=true;b.innerHTML='<span class="spin"></span>Copying…';
    const r=await api('backup');
    b.disabled=false;b.innerHTML='💾 Back up saves to Desktop';
    if(r.error){toast('⚠️ '+r.error);return;}
    $('#bkres').innerHTML=`<div class="warn" style="color:var(--green);background:rgba(169,182,101,.12);border-color:transparent">✓ Backed up ${r.count} files to:<br>${esc(r.path)}</div>`;
    toast('✓ Saves backed up');
  };
}

/* ---------- Screenshots ---------- */
async function renderScreens(){
  const r=await api('screens');
  if(!r.items.length){$('#content').innerHTML='<div class="emptystate"><div class="big">📸</div>No screenshots on this card.<br><span class="muted">Captured photos from your Pocket show up here.</span></div>';return;}
  let g=r.items.map(i=>`<img loading="lazy" src="/shot?t=${T}&p=${encodeURIComponent(i.path)}" title="${esc(i.name)}">`).join('');
  $('#content').innerHTML=`<div class="row"><button class="btn ghost" onclick="openFolder('screenshots')">Open in Finder</button>
    <span class="muted" style="margin:0">${r.count} screenshot(s)</span></div><div class="gallery">${g}</div>`;
}

/* ---------- Cores ---------- */
let CATALOG=null, coreQ='', coreShowInstalled=false;
function coreGames(pid){const s=(STATE.systems||[]).find(x=>x.id===pid);return s?s.count:0;}
function renderCores(){
  const cores=STATE.cores.slice().sort((a,b)=>(a.shortname||a.id).localeCompare(b.shortname||b.id));
  let rows=cores.map(c=>{
    const n=coreGames(c.platform);
    const g=n>0?`<span class="tag has">${n}</span>`:`<span style="color:var(--dim)">—</span>`;
    return `<tr><td><b>${esc(c.shortname||c.id)}</b><div class="muted" style="margin:0">${esc(c.description||'')}</div></td>
      <td>${esc(c.author)}</td><td>${esc(c.version)}</td><td>${g}</td>
      <td style="text-align:right;white-space:nowrap">
        ${c.url?`<span class="cardlink" onclick="openUrl('${esc(c.url)}')">GitHub ↗</span>&nbsp;&nbsp;`:''}
        <span class="cardlink" style="color:var(--red)" onclick="uninstallCore('${esc(c.id)}')">Uninstall</span>
      </td></tr>`;
  }).join('');
  const corePids=new Set(STATE.cores.map(c=>c.platform));
  const orphans=(STATE.systems||[]).filter(s=>!corePids.has(s.id));
  const sweepBtn=orphans.length
    ? `<button class="btn ghost" onclick="sweepCores()" title="Delete BIOS/support files and menu entries left behind by cores you removed">🧽 Remove ${orphans.length} leftover system${orphans.length>1?'s':''}</button>` : '';
  $('#content').innerHTML=`<div class="panelbox" style="display:flex;justify-content:space-between;align-items:center;gap:16px;flex-wrap:wrap">
      <div style="min-width:240px"><h3>${cores.length} cores installed</h3>
      <p style="margin:0">Each core is one emulated system. Browse the catalog to add more, prune ones you don't use, or uninstall individually.</p></div>
      <div style="display:flex;gap:8px;flex-wrap:wrap">
        <button class="btn" onclick="showCatalog()">＋ Browse &amp; install</button>
        <button class="btn ghost" onclick="keepEssentialCores()" title="Uninstall every core that none of your installed games need">✂ Keep only essential</button>
        ${sweepBtn}
      </div></div>
    <div class="panelbox" style="padding:6px 0"><table><thead><tr><th>System</th><th>Author</th><th>Version</th><th>Games</th><th></th></tr></thead><tbody>${rows}</tbody></table></div>
    <div id="catalogwrap"></div>`;
}
async function uninstallCore(id){
  const c=(STATE.cores||[]).find(x=>x.id===id)||{};
  const name=c.shortname||id;
  if(!confirm('Uninstall "'+name+'"?\n\nThis removes the core (the emulated system) from your card. Your games and saves are kept.'))return;
  toast('<span class="spin"></span>Uninstalling '+esc(name)+'…',60000);
  const r=await api('coreuninstall','&id='+encodeURIComponent(id));
  if(r.error){toast('⚠️ '+r.error);return;}
  toast('✓ Uninstalled '+esc(name));
  CATALOG=null;
  STATE=await api('state');$('#b-cores').textContent=STATE.totals.cores;
  renderCores();
}
async function keepEssentialCores(){
  const withGames=new Set((STATE.systems||[]).filter(s=>s.count>0).map(s=>s.id));
  if(!withGames.size){toast('No installed games found — add games first, or this would remove every core.');return;}
  const removable=STATE.cores.filter(c=>!withGames.has(c.platform));
  if(!removable.length){toast('All your cores are already essential.');return;}
  if(!confirm('Keep only essential cores?\n\nThis uninstalls '+removable.length+' core(s) that none of your installed games use, and keeps '+(STATE.cores.length-removable.length)+'. Your games and saves are untouched.'))return;
  toast('<span class="spin"></span>Removing unused cores…',120000);
  const r=await api('coreessential');
  if(r.error){toast('⚠️ '+r.error);return;}
  toast('✓ Kept '+r.keptCount+' essential core(s) · removed '+r.removedCount);
  CATALOG=null;
  STATE=await api('state');$('#b-cores').textContent=STATE.totals.cores;
  renderCores();
}
async function sweepCores(){
  if(!confirm('Remove leftover files from uninstalled systems?\n\nThese are BIOS/support files and empty menu entries for cores you removed. Real game files are kept (it checks the online catalog to tell them apart). Your games and saves are safe.'))return;
  toast('<span class="spin"></span>Cleaning up leftovers…',120000);
  const r=await api('coresweep');
  if(r.error){toast('⚠️ '+r.error);return;}
  let msg='✓ Removed '+r.removedCount+' leftover system'+(r.removedCount===1?'':'s');
  if(r.kept&&r.kept.length)msg+=' · kept '+r.kept.length+' that still have games';
  if(r.offline)msg+=' (offline — couldn\'t reach the catalog, so only fully-empty systems were cleared)';
  toast(msg,4200);
  STATE=await api('state');
  $('#b-games').textContent=STATE.totals.games;$('#b-cores').textContent=STATE.totals.cores;
  renderCores();
}
async function showCatalog(){
  const w=$('#catalogwrap');
  w.innerHTML='<div class="panelbox"><div class="muted" style="margin:0"><span class="spin"></span>Loading the core catalog…</div></div>';
  w.scrollIntoView({behavior:'smooth',block:'start'});
  if(!CATALOG){const r=await api('catalog');if(r.error){w.innerHTML='<div class="panelbox"><div class="warn">⚠️ '+esc(r.error)+'</div></div>';return;}CATALOG=r.items;}
  drawCatalog();
}
function drawCatalog(){
  const w=$('#catalogwrap'), ql=coreQ.trim().toLowerCase();
  let items=CATALOG.filter(c=>coreShowInstalled||!c.installed);
  if(ql)items=items.filter(c=>(c.name+' '+c.id+' '+c.manufacturer).toLowerCase().includes(ql));
  const avail=CATALOG.filter(c=>!c.installed).length;
  let rows=items.map(c=>{
    const meta=[c.manufacturer,c.year,c.category].filter(Boolean).join(' · ');
    const action=c.installed
      ? `<span class="pill ok">installed</span>`
      : `<button class="btn" onclick="installCore(this,'${esc(c.id)}')">Install</button>`;
    return `<tr><td><b>${esc(c.name)}</b><div class="muted" style="margin:0">${esc(c.id)}${c.requiresLicense?' · needs a license file':''}</div></td>
      <td>${esc(meta)}</td><td>${esc(c.version)}</td><td style="text-align:right">${action}</td></tr>`;
  }).join('')||'<tr><td colspan="4"><div class="muted" style="margin:0">No cores match.</div></td></tr>';
  w.innerHTML=`<div class="section-title" style="margin-top:8px">Core catalog</div>
    <div class="panelbox"><div class="row" style="margin:0">
      <input type="search" id="coreq" placeholder="Search the catalog…" value="${esc(coreQ)}">
      <label class="toggle"><input type="checkbox" id="csi" ${coreShowInstalled?'checked':''}> show installed</label>
      <span class="muted" style="margin:0">${avail} available to install</span>
    </div></div>
    <div class="panelbox" style="padding:6px 0"><table><thead><tr><th>System</th><th>Maker</th><th>Version</th><th></th></tr></thead><tbody>${rows}</tbody></table></div>`;
  $('#coreq').addEventListener('input',e=>{coreQ=e.target.value;drawCatalog();});
  $('#csi').addEventListener('change',e=>{coreShowInstalled=e.target.checked;drawCatalog();});
}
async function installCore(btn,id){
  const cat=(CATALOG||[]).find(c=>c.id===id)||{};
  const name=cat.name||id;
  btn.disabled=true;btn.innerHTML='<span class="spin"></span>Installing…';
  const r=await api('coreinstall','&id='+encodeURIComponent(id));
  if(r.error){toast('⚠️ '+r.error);btn.disabled=false;btn.textContent='Install';return;}
  toast('✓ Installed '+esc(name));
  const it=CATALOG.find(c=>c.id===id);if(it)it.installed=true;
  STATE=await api('state');$('#b-cores').textContent=STATE.totals.cores;
  drawCatalog();
}

/* ---------- Storage ---------- */
async function renderStorage(){
  const r=await api('storage');
  const pct=Math.round(100*(r.totalBytes-r.freeBytes)/r.totalBytes);
  let rows=r.items.map(i=>{
    const w=Math.max(1,Math.round(100*i.bytes/(r.totalBytes-r.freeBytes||1)));
    return `<tr><td><b>${esc(i.name)}</b></td><td style="width:55%"><div class="bar"><i style="width:${w}%"></i></div></td><td style="text-align:right">${i.size}</td></tr>`;
  }).join('');
  $('#content').innerHTML=`<div class="panelbox"><h3>${r.used} used · ${r.free} free</h3>
    <div class="bar" style="height:18px;margin-top:10px"><i style="width:${pct}%"></i></div>
    <p style="margin-top:10px">${pct}% of ${r.total} full</p></div>
    <div class="panelbox" style="padding:6px 0"><table><tbody>${rows}</tbody></table></div>`;
}

/* ---------- Maintenance ---------- */
function renderMaint(){
  $('#content').innerHTML=`
   <div class="panelbox"><h3>Free up space</h3>
     <p>Removes hidden junk files macOS/Windows leave behind (._files, .DS_Store, Spotlight & trash data).
        Safe — none of your games or saves are touched.</p>
     <button class="btn ghost" id="clean">🧹 Clean junk files</button></div>
   <div class="panelbox"><h3>Repair folder structure</h3>
     <p>Re-creates any missing standard folders (Assets, Saves, Settings, Memories…) and the drop-spots
        for common systems. Safe — nothing is deleted.</p>
     <button class="btn ghost" id="repair">🔧 Create / repair folders</button></div>
   <div class="panelbox" style="border-color:#5a2f2c"><h3 style="color:var(--red)">Danger zone — Full Reset</h3>
     <p>Erases <b>all ROMs, saves and personal data</b> from the card but <b>keeps your installed cores</b>,
        leaving it like a fresh setup. This cannot be undone.</p>
     <p>Type <b>ERASE</b> to enable the button:</p>
     <div class="row"><input type="search" id="confirm" placeholder="Type ERASE" style="max-width:200px">
       <button class="btn danger" id="reset" disabled style="opacity:.5">Erase card (keep cores)</button></div></div>`;
  $('#clean').onclick=async()=>{const b=$('#clean');b.disabled=true;b.innerHTML='<span class="spin"></span>Cleaning…';
    const r=await api('clean');b.disabled=false;b.innerHTML='🧹 Clean junk files';
    toast(r.error?('⚠️ '+r.error):('✓ Cleaned — '+r.freed+' freed'));};
  $('#repair').onclick=async()=>{const b=$('#repair');b.disabled=true;b.innerHTML='<span class="spin"></span>Working…';
    const r=await api('setup','&vol='+encodeURIComponent(STATE.card.path));b.disabled=false;b.innerHTML='🔧 Create / repair folders';
    toast(r.error?('⚠️ '+r.error):'✓ Folders ready');STATE=await api('state');};
  const ci=$('#confirm'),rb=$('#reset');
  ci.addEventListener('input',()=>{const ok=ci.value==='ERASE';rb.disabled=!ok;rb.style.opacity=ok?1:.5;});
  rb.onclick=async()=>{rb.disabled=true;rb.innerHTML='<span class="spin"></span>Erasing…';
    const r=await api('reset','&confirm='+encodeURIComponent(ci.value));
    if(r.error){toast('⚠️ '+r.error);rb.disabled=false;rb.innerHTML='Erase card (keep cores)';return;}
    toast('✓ Card reset — cores kept');STATE=await api('state');boot();go('library');
    document.querySelectorAll('#nav a').forEach(x=>x.classList.remove('on'));
    document.querySelector('#nav a[data-tab=library]').classList.add('on');};
}

boot();
</script>
</body></html>
HTMLPAGE
    $html =~ s/__TOKEN__/$TOKEN/g;
    return $html;
}
