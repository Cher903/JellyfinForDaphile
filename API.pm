package Plugins::Jellyfin::API;

# REST client for the Jellyfin server, used by the Jellyfin LMS plugin.
#
# Two ways to authenticate:
#   1. username + password  -> POST /Users/AuthenticateByName, token is cached
#   2. an API key created in the Jellyfin dashboard (Settings -> API Keys)
#
# Playback uses /Audio/{itemId}/universal: Jellyfin decides itself whether the
# original file can be direct-streamed or has to be transcoded.

use strict;

use JSON::XS::VersionOneAndTwo;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use URI::Escape qw(uri_escape_utf8);

my $prefs = preferences('plugin.jellyfin');
my $log   = logger('plugin.jellyfin');

use constant {
	CLIENT_ID => 'Daphile-LMS-Jellyfin',
	DEVICE_ID => 'lms-jellyfin-plugin',
	VERSION   => '0.1.0',
};

sub isConfigured {
	return ( $prefs->get('apikey') && $prefs->get('serverurl') )
		|| ( $prefs->get('username')
			&& $prefs->get('password')
			&& $prefs->get('serverurl') );
}

sub baseUrl {
	my $url = $prefs->get('serverurl') || return '';
	$url =~ s|/+$||;
	return $url;
}

sub _cache {
	return Slim::Utils::Cache->new();
}

sub _token {
	if ( my $key = $prefs->get('apikey') ) {
		return $key;
	}
	return _cache()->get('jellyfin_token');
}

sub userId {
	my $id = _cache()->get('jellyfin_user_id');
	return defined $id ? $id : '';
}

# ---------------------------------------------------------------------------
# connect: make sure we have a token and (if possible) a user id
# ---------------------------------------------------------------------------

sub connect {
	my ( $class, %args ) = @_;

	my $cb  = $args{cb} || sub {};
	my $err = $args{err} || sub {};

	unless ( isConfigured() ) {
		return $err->( string('PLUGIN_JELLYFIN_NOT_CONFIGURED') );
	}

	if ( _token() ) {
		return _ensureUserId( $cb, $err );
	}

	_authenticate(
		sub { _ensureUserId( $cb, $err ) },
		$err,
	);
}

sub _authenticate {
	my ( $cb, $err ) = @_;

	my $server = baseUrl();
	unless ( $server ) {
		return $err->( string('PLUGIN_JELLYFIN_ERROR_NOSERVER') );
	}

	$log->info("Authenticating against Jellyfin server $server");

	my $authHeader = sprintf(
		'MediaBrowser Client="%s", Device="Logitech Media Server", DeviceId="%s", Version="%s"',
		CLIENT_ID, DEVICE_ID, VERSION,
	);

	my $body = to_json( {
		Username => $prefs->get('username'),
		Pw       => $prefs->get('password'),
	} );

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $res = eval { from_json( $http->content ) };

			if ( $@ || !ref $res || !$res->{AccessToken} ) {
				$log->error("Jellyfin authentication failed: " . ( $@ || 'no access token' ));
				return $err->( string('PLUGIN_JELLYFIN_ERROR_AUTH') );
			}

			my $cache = _cache();
			$cache->set( 'jellyfin_token', $res->{AccessToken}, '30days' );
			$cache->set( 'jellyfin_user_id', ( $res->{User} && $res->{User}{Id} ) || '', '30days' );

			$log->info("Jellyfin authentication successful");

			$cb->();
		},
		sub {
			my $http = shift;
			$log->error( "Jellyfin authentication request failed: ", $http->error || $http->code );
			$err->( string( $http->code == 401 ? 'PLUGIN_JELLYFIN_ERROR_AUTH' : 'PLUGIN_JELLYFIN_ERROR_CONNECT' ) );
		},
		{ timeout => 15 },
	)->post(
		$server . '/Users/AuthenticateByName',
		'Content-Type'         => 'application/json',
		'X-Emby-Authorization' => $authHeader,
		$body,
	);
}

# with an API key we do not get a user id from the login call; try to
# discover one, but keep going with userless endpoints if we can not
sub _ensureUserId {
	my ( $cb, $err ) = @_;

	if ( userId() ) {
		return $cb->();
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $res = eval { from_json( $http->content ) };

			if ( !$@ && ref $res eq 'ARRAY' && scalar @$res ) {
				_cache()->set( 'jellyfin_user_id', $res->[0]{Id} || '', '30days' );
			}

			$cb->();
		},
		sub {
			# not fatal - userless endpoints (/Items, /UserViews) still work
			$cb->();
		},
		{ timeout => 15 },
	)->get( baseUrl() . '/Users', _headers() );
}

# ---------------------------------------------------------------------------
# requests
# ---------------------------------------------------------------------------

sub get {
	my ( $class, %args ) = @_;

	my $cb  = $args{cb}  || sub {};
	my $err = $args{err} || sub {};

	my $url = baseUrl() . _expandPath( $args{path} || '' );

	if ( my $params = $args{params} ) {
		$url .= '?' . join( '&', map {
			$_ . '=' . uri_escape_utf8( $params->{$_} // '' )
		} keys %$params );
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $res = eval { from_json( $http->content ) };

			if ( $@ || !ref $res ) {
				$log->error("Jellyfin API response could not be decoded for $url");
				return $err->( string('PLUGIN_JELLYFIN_ERROR_RESPONSE') );
			}

			$cb->($res);
		},
		sub {
			my $http = shift;

			# if the cached token expired, authenticate again and retry once
			if ( $http->code == 401 && !$args{retried} && !$prefs->get('apikey') ) {
				$log->info("Jellyfin token rejected - re-authenticating");
				_cache()->remove('jellyfin_token');

				_authenticate(
					sub { __PACKAGE__->get( %args, retried => 1 ) },
					$err,
				);
				return;
			}

			$log->error( "Jellyfin API request failed for $url: ", $http->error || $http->code );
			$err->( $http->error || ( $http->code || 'unknown error' ) );
		},
		{ timeout => 15 },
	)->get( $url, _headers() );
}

sub _headers {
	my @headers = (
		'Accept' => 'application/json',
		'Authorization' => sprintf(
			'MediaBrowser Client="%s", Device="Logitech Media Server", DeviceId="%s", Version="%s"',
			CLIENT_ID, DEVICE_ID, VERSION,
		),
	);

	if ( my $token = _token() ) {
		push @headers, 'X-Emby-Token' => $token;
	}

	return @headers;
}

sub _expandPath {
	my $path = shift;

	if ( $path =~ /\{userId\}/ ) {
		if ( my $uid = userId() ) {
			$path =~ s/\{userId\}/$uid/g;
		}
		else {
			# apikey without a discoverable user id: use userless endpoints
			$path =~ s{/Users/\{userId\}/Views}{/UserViews};
			$path =~ s{/Users/\{userId\}/Items}{/Items};
		}
	}

	return $path;
}

# ---------------------------------------------------------------------------
# streaming / images
# ---------------------------------------------------------------------------

# URL the player can stream directly from Jellyfin; the universal endpoint
# direct-streams the original file when possible and transcodes otherwise
sub streamUrl {
	my ( $class, $itemId ) = @_;

	my %params = (
		api_key             => _token(),
		DeviceId            => DEVICE_ID,
		Container           => 'mp3,aac,m4a,flac,opus,ogg,wav,webma',
		MaxStreamingBitrate => $prefs->get('bitrate') || 999999999,
	);

	return baseUrl() . "/Audio/$itemId/universal?"
		. join( '&', map { $_ . '=' . uri_escape_utf8( $params{$_} ) } sort keys %params );
}

sub imageUrl {
	my ( $class, $itemId, $size ) = @_;
	$size ||= 128;

	return baseUrl() . "/Items/$itemId/Images/Primary?maxWidth=$size&maxHeight=$size";
}

1;
