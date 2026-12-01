package Plugins::YouTubeMusic::PlaylistProtocolHandler;

# Lightweight pseudo-protocol handler for ytmplaylist://BROWSE_ID URLs.
# This handler never streams audio itself — it only implements
# explodePlaylist, which LMS calls when the user chooses "Play" or "Add"
# on a playlist/album menu item. We fetch every track in the playlist via
# the proxy and hand back the full list of ytm:// track URLs, which LMS
# then loads into the real playback queue (enabling prefetch, track
# advance, etc. exactly as if each song had been added individually).

use strict;
use warnings;

use Slim::Player::Playlist;
use Slim::Utils::Log;
use URI::Escape qw(uri_escape_utf8 uri_unescape);
use Plugins::YouTubeMusic::API;
use Plugins::YouTubeMusic::ProtocolHandler;

my $log = Slim::Utils::Log->addLogCategory({
    category     => 'plugin.youtubemusic',
    defaultLevel => 'INFO',
    description  => 'PLUGIN_YOUTUBEMUSIC',
});

sub isRemote { 1 }
sub isPlaylist { 1 }
sub isPlaylistURL { 1 }
sub canDirectStream { 0 }
sub contentType { 'ytmplaylist' }
sub getFormatForURL { 'ytmplaylist' }

sub explodePlaylist {
    my ($class, $client, $uri, $callback) = @_;

    my ($alarm) = $uri =~ m{^ytm-alarm://(.+)$};
    if (defined $alarm) {
        $log->info("Exploding alarm $alarm");
        Plugins::YouTubeMusic::ProtocolHandler::cancel_radio($client) if $client;
        return _explode_alarm($client, $callback, $alarm);
    }

    my ($browse_id) = $uri =~ m{^ytmplaylist://(.+)$};
    unless ($browse_id) {
        $log->error("Malformed playlist URL: $uri");
        $callback->([]);
        return;
    }

    $log->info("Exploding playlist browseId=$browse_id");
    Plugins::YouTubeMusic::ProtocolHandler::cancel_radio($client) if $client;

    return _explode_liked($client, $callback) if $browse_id eq 'liked';
    return _explode_feed($client, $callback) if $browse_id eq 'feed';
    return _explode_recap($client, $callback) if $browse_id eq 'recap';
    return _explode_browse($client, $callback, $browse_id);
}

sub _explode_browse {
    my ($client, $callback, $browse_id) = @_;
    Plugins::YouTubeMusic::API->browsePlaylist($browse_id, sub {
        my $data = shift;
        _emit_tracks($client, $callback, ($data && ref $data eq 'HASH') ? $data->{items} : undef, $browse_id);
    }, $client);
}

sub _explode_liked {
    my ($client, $callback) = @_;
    Plugins::YouTubeMusic::API->liked(sub {
        my $data = shift;
        _emit_tracks($client, $callback, ($data && ref $data eq 'HASH') ? $data->{items} : undef, 'liked');
    }, $client);
}

sub _explode_feed {
    my ($client, $callback) = @_;
    Plugins::YouTubeMusic::API->browseHome(sub {
        my $sections = shift;
        my @songs;
        my $playlist;
        if (ref $sections eq 'ARRAY') {
            for my $section (@{$sections}) {
                next unless ref $section eq 'HASH';
                for my $item (@{ $section->{items} || [] }) {
                    next unless ref $item eq 'HASH';
                    if ($item->{videoId}) {
                        push @songs, $item;
                    } elsif (!$playlist && ($item->{type} || '') eq 'playlist' && $item->{browseId}) {
                        $playlist = $item->{browseId};
                    }
                    last if @songs >= 40;
                }
                last if @songs >= 40;
            }
        }
        if (@songs) {
            return _emit_tracks($client, $callback, \@songs, 'feed');
        }
        if ($playlist) {
            return _explode_browse($client, $callback, $playlist);
        }
        _explode_liked($client, $callback);
    }, $client);
}

sub _explode_recap {
    my ($client, $callback) = @_;
    Plugins::YouTubeMusic::API->browseHome(sub {
        my $sections = shift;
        my $found = _recap_id($sections);
        if ($found) {
            return _explode_browse($client, $callback, $found);
        }
        Plugins::YouTubeMusic::API->library('playlists', sub {
            my $rows = shift;
            if (ref $rows eq 'ARRAY') {
                for my $pl (@{$rows}) {
                    next unless ref $pl eq 'HASH' && $pl->{browseId};
                    if (($pl->{title} || '') =~ /recap|replay|r[eé]cap/i) {
                        return _explode_browse($client, $callback, $pl->{browseId});
                    }
                }
            }
            $log->info('No Recap playlist, using liked songs');
            _explode_liked($client, $callback);
        }, $client);
    }, $client);
}

sub _recap_id {
    my $sections = shift;
    return '' unless ref $sections eq 'ARRAY';
    for my $section (@{$sections}) {
        next unless ref $section eq 'HASH';
        my $shelf = $section->{title} || '';
        for my $item (@{ $section->{items} || [] }) {
            next unless ref $item eq 'HASH' && ($item->{type} || '') eq 'playlist' && $item->{browseId};
            my $text = $shelf . ' ' . ($item->{title} || '');
            return $item->{browseId} if $text =~ /recap|replay|r[eé]cap/i;
        }
    }
    return '';
}

sub _emit_tracks {
    my ($client, $callback, $items, $label, $on_empty) = @_;
    unless ($items && ref $items eq 'ARRAY') {
        return $on_empty->() if $on_empty;
        $log->error("Failed to explode playlist $label");
        $callback->([]);
        return;
    }

    my @urls;
    my $prefetched = 0;
    for my $track (@{$items}) {
        next unless ref $track eq 'HASH' && $track->{videoId};
        Plugins::YouTubeMusic::ProtocolHandler->primeMetadata($track->{videoId}, $track);
        if ($prefetched < 3) {
            Plugins::YouTubeMusic::API->prefetch($track->{videoId}, sub {}, $client);
            $prefetched++;
        }
        my $url = "ytm://$track->{videoId}";
        push @urls, $url;
        if ($track->{title}) {
            my $lms_track = Slim::Schema->objectForUrl({ url => $url, create => 1 });
            if ($lms_track) {
                $lms_track->title($track->{title});
                $lms_track->artist($track->{artist} || '');
                $lms_track->update();
            }
        }
    }

    unless (@urls) {
        return $on_empty->() if $on_empty;
        $callback->([]);
        return;
    }
    _mix($client, \@urls);
    $log->info("Exploded playlist $label into " . scalar(@urls) . " tracks");
    $callback->(\@urls);
}

sub _alarm_get {
    my ($client, $path, $cb) = @_;
    my $account = Plugins::YouTubeMusic::Plugin->alarmAccountId($client);
    Plugins::YouTubeMusic::API->accountGet($path, $account, $cb);
}

sub _backup {
    my ($client, $callback) = @_;
    $log->info('No alarm tracks, using the server backup sound');
    $callback->(['loop://html/slim-backup-alarm.mp3']);
}

sub _home_buckets {
    my $sections = shift;
    my (@songs, @playlists);
    if (ref $sections eq 'ARRAY') {
        for my $section (@{$sections}) {
            next unless ref $section eq 'HASH';
            for my $item (@{$section->{items} || []}) {
                next unless ref $item eq 'HASH';
                if ($item->{videoId} && @songs < 40) {
                    push @songs, $item;
                } elsif (($item->{type} || '') eq 'playlist' && $item->{browseId}) {
                    push @playlists, $item;
                }
            }
        }
    }
    return (\@songs, \@playlists);
}

sub _explode_alarm {
    my ($client, $callback, $body) = @_;
    return _explode_alarm_feed($client, $callback) if $body eq 'feed';
    return _explode_alarm_random($client, $callback) if $body eq 'random';
    return _explode_alarm_liked($client, $callback) if $body eq 'liked';
    if ($body =~ m{^playlist/(.+)$}) {
        return _explode_alarm_browse($client, $callback, uri_unescape($1), sub {
            _explode_alarm_feed($client, $callback);
        });
    }
    if ($body =~ m{^mood/([^/]+)/random$}) {
        return _explode_alarm_mood($client, $callback, uri_unescape($1), undef);
    }
    if ($body =~ m{^mood/([^/]+)/(.+)$}) {
        return _explode_alarm_mood($client, $callback, uri_unescape($1), uri_unescape($2));
    }
    _backup($client, $callback);
}

sub _explode_alarm_browse {
    my ($client, $callback, $browse_id, $on_empty) = @_;
    _alarm_get($client, '/playlist?browseId=' . uri_escape_utf8($browse_id), sub {
        my $data = shift;
        my $items = (ref $data eq 'HASH') ? $data->{items} : undef;
        _emit_tracks($client, $callback, $items, $browse_id, $on_empty);
    });
}

sub _explode_alarm_feed {
    my ($client, $callback) = @_;
    _alarm_get($client, '/browse/home', sub {
        my ($songs, $playlists) = _home_buckets(shift);
        if (@{$songs}) {
            return _emit_tracks($client, $callback, $songs, 'feed', sub { _backup($client, $callback) });
        }
        if (@{$playlists}) {
            return _explode_alarm_browse($client, $callback, $playlists->[0]{browseId}, sub {
                _explode_alarm_liked($client, $callback, 1);
            });
        }
        _explode_alarm_liked($client, $callback, 1);
    });
}

sub _explode_alarm_liked {
    my ($client, $callback, $from_feed) = @_;
    _alarm_get($client, '/library/liked', sub {
        my $data = shift;
        my $items = (ref $data eq 'HASH') ? $data->{items} : undef;
        my $on_empty = $from_feed
            ? sub { _backup($client, $callback) }
            : sub { _explode_alarm_feed($client, $callback) };
        _emit_tracks($client, $callback, $items, 'liked', $on_empty);
    });
}

sub _explode_alarm_random {
    my ($client, $callback) = @_;
    _alarm_get($client, '/browse/home', sub {
        my ($songs, $playlists) = _home_buckets(shift);
        my @choices;
        push @choices, { playlist => $_ } for @{$playlists};
        push @choices, { songs => $songs } if @{$songs};
        unless (@choices) {
            return _explode_alarm_feed($client, $callback);
        }
        my $pick = $choices[int(rand(@choices))];
        if ($pick->{playlist}) {
            return _explode_alarm_browse($client, $callback, $pick->{playlist}{browseId}, sub {
                _explode_alarm_feed($client, $callback);
            });
        }
        _emit_tracks($client, $callback, $pick->{songs}, 'random', sub {
            _explode_alarm_feed($client, $callback);
        });
    });
}

sub _mood_ids {
    my $data = shift;
    my @ids;
    return @ids unless ref $data eq 'ARRAY';
    for my $section (@{$data}) {
        next unless ref $section eq 'HASH';
        for my $item (@{$section->{items} || []}) {
            next unless ref $item eq 'HASH' && $item->{browseId};
            push @ids, $item->{browseId};
        }
    }
    return @ids;
}

sub _explode_alarm_mood {
    my ($client, $callback, $params, $browse_id) = @_;
    my $path = '/browse/mood_category?browseId=FEmusic_moods_and_genres_category&params='
        . uri_escape_utf8($params);
    _alarm_get($client, $path, sub {
        my @ids = _mood_ids(shift);
        my $pick;
        if ($browse_id) {
            ($pick) = grep { $_ eq $browse_id } @ids;
            $pick ||= $ids[int(rand(@ids))] if @ids;
        } elsif (@ids) {
            $pick = $ids[int(rand(@ids))];
        }
        unless ($pick) {
            return _explode_alarm_feed($client, $callback);
        }
        _explode_alarm_browse($client, $callback, $pick, sub {
            my @rest = grep { $_ ne $pick } @ids;
            if (@rest) {
                return _explode_alarm_browse($client, $callback, $rest[int(rand(@rest))], sub {
                    _explode_alarm_feed($client, $callback);
                });
            }
            _explode_alarm_feed($client, $callback);
        });
    });
}

sub _mix {
    my ($client, $urls) = @_;
    return if !$client || !$urls || @$urls < 2;
    my $mode = eval { Slim::Player::Playlist::shuffle($client) } || 0;
    return if !$mode;
    for (my $i = $#$urls; $i > 0; $i--) {
        my $j = int(rand($i + 1));
        @{$urls}[$i, $j] = @{$urls}[$j, $i];
    }
}

1;
