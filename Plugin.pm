package Plugins::Jellyfin::Plugin;

# Jellyfin plugin for Logitech Media Server / Daphile
#
# Lets you browse and play the music library of a Jellyfin server
# on any Squeezebox-compatible player (Squeezebox, Squeezelite, Daphile, ...).
#
# The plugin talks to the Jellyfin REST API and plays tracks through the
# universal audio endpoint, so transcoding is handled by Jellyfin.
#
# License: GPL v2

use strict;
use base qw(Slim::Plugin::OPMLBased);

use JSON::XS::VersionOneAndTwo;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

use Plugins::Jellyfin::API;

if ( main::WEBUI ) {
	require Slim::Plugin::Jellyfin::Settings;
}

my $log = Slim::Utils::Log->addLogCategory( {
	'category'     => 'plugin.jellyfin',
	'defaultLevel' => 'ERROR',
	'description'  => 'PLUGIN_JELLYFIN',
} );

my $prefs = preferences('plugin.jellyfin');

sub initPlugin {
	my $class = shift;

	$prefs->init( {
		serverurl => '',
		username  => '',
		password  => '',
		apikey    => '',
		bitrate   => 0,          # 0 = play original file, otherwise max kbps
	} );

	if ( main::WEBUI ) {
		Slim::Plugin::Jellyfin::Settings->new();
	}

	$class->SUPER::initPlugin(
		feed   => \&feedHandler,
		tag    => 'jellyfin',
		menu   => 'apps',
		is_app => 1,
		weight => 40,
	);
}

sub getDisplayName {
	return 'PLUGIN_JELLYFIN';
}

# this is an app, not a per-player plugin menu entry
sub playerMenu { }

sub feedHandler {
	my ( $client, $cb, $args ) = @_;

	if ( !Plugins::Jellyfin::API::isConfigured() ) {
		return $cb->( {
			name  => $client->string('PLUGIN_JELLYFIN'),
			items => [ {
				type => 'text',
				name => cstring( $client, 'PLUGIN_JELLYFIN_NOT_CONFIGURED' ),
			} ],
		} );
	}

	Plugins::Jellyfin::API->connect(
		client => $client,
		cb     => sub { _rootMenu( $client, $cb ) },
		err    => sub {
			my $error = shift;
			$cb->( {
				name  => $client->string('PLUGIN_JELLYFIN'),
				items => [ { type => 'text', name => cstring( $client, 'PLUGIN_JELLYFIN_ERROR', $error ) } ],
			} );
		},
	);
}

# ---------------------------------------------------------------------------
# top level menu: libraries ("views"), playlists, search
# ---------------------------------------------------------------------------

sub _rootMenu {
	my ( $client, $cb ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Views',
		cb     => sub {
			my $res = shift;
			my @items;

			for my $view ( @{ $res->{Items} || [] } ) {
				# only show music libraries; show everything else if the type is unknown (mixed)
				next if $view->{CollectionType} && $view->{CollectionType} ne 'music';

				push @items, {
					name        => $view->{Name},
					icon        => Plugins::Jellyfin::API->imageUrl( $view->{Id}, 128 ),
					url         => \&_libraryMenu,
					passthrough => [ {
						viewId => $view->{Id},
						name   => $view->{Name},
					} ],
				};
			}

			my $searchViewId = @items ? $items[0]->{passthrough}[0]{viewId} : undef;

			push @items, {
				name => cstring( $client, 'PLUGIN_JELLYFIN_PLAYLISTS' ),
				url  => \&_playlists,
				icon => 'html/images/playlists.png',
			};

			if ( $searchViewId ) {
				push @items, {
					name        => cstring( $client, 'PLUGIN_JELLYFIN_SEARCH' ),
					type        => 'search',
					url         => \&_search,
					passthrough => [ { viewId => $searchViewId } ],
				};
			}

			$cb->( {
				name  => $client->string('PLUGIN_JELLYFIN'),
				items => \@items,
			} );
		},
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _libraryMenu {
	my ( $client, $cb, $args, $pt ) = @_;
	my $viewId = $pt->{viewId};
	my $pass   = [ { viewId => $viewId } ];

	$cb->( {
		name  => $pt->{name},
		items => [
			{
				name        => cstring( $client, 'PLUGIN_JELLYFIN_ALBUMS' ),
				url         => \&_albumList,
				passthrough => $pass,
				icon        => 'html/images/albums.png',
			},
			{
				name        => cstring( $client, 'PLUGIN_JELLYFIN_ARTISTS' ),
				url         => \&_artistList,
				passthrough => $pass,
				icon        => 'html/images/artists.png',
			},
			{
				name        => cstring( $client, 'PLUGIN_JELLYFIN_GENRES' ),
				url         => \&_genreList,
				passthrough => $pass,
				icon        => 'html/images/genres.png',
			},
			{
				name        => cstring( $client, 'PLUGIN_JELLYFIN_RECENTLY_ADDED' ),
				url         => \&_albumList,
				passthrough => [ { viewId => $viewId, recent => 1 } ],
				icon        => 'html/images/new_music.png',
			},
			{
				name        => cstring( $client, 'PLUGIN_JELLYFIN_ALL_SONGS' ),
				url         => \&_songList,
				passthrough => $pass,
				icon        => 'html/images/albums.png',
			},
		],
	} );
}

# ---------------------------------------------------------------------------
# albums
# ---------------------------------------------------------------------------

sub _albumList {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{viewId},
			IncludeItemTypes => 'MusicAlbum',
			Recursive        => 'true',
			SortBy           => $pt->{recent} ? 'DateCreated,SortName' : 'SortName',
			SortOrder        => $pt->{recent} ? 'Descending' : 'Ascending',
			Limit            => 300,
			Fields           => 'PrimaryImageAspectRatio,ProductionYear',
		},
		cb  => sub { _albumMenuDone( $client, $cb, shift ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _albumMenuDone {
	my ( $client, $cb, $res ) = @_;

	my @items;
	for my $album ( @{ $res->{Items} || [] } ) {
		push @items, {
			name        => _albumName($album),
			icon        => Plugins::Jellyfin::API->imageUrl( $album->{Id}, 256 ),
			url         => \&_albumTracks,
			passthrough => [ {
				albumId => $album->{Id},
				name    => _albumName($album),
			} ],
		};
	}

	$cb->( {
		name  => cstring( $client, 'PLUGIN_JELLYFIN_ALBUMS' ),
		items => \@items,
	} );
}

sub _albumName {
	my $album = shift;

	my $name = $album->{Name} || '';
	my $artist = $album->{AlbumArtist} || ( ref $album->{Artists} ? $album->{Artists}[0] : $album->{Artists} ) || '';

	my $label = $name;
	if ( $artist && $label !~ /^\Q$artist\E\s*-\s*/ ) {
		$label = "$artist - $label";
	}
	if ( $album->{ProductionYear} ) {
		$label .= " ($album->{ProductionYear})";
	}

	return $label;
}

sub _albumTracks {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{albumId},
			IncludeItemTypes => 'Audio',
			SortBy           => 'ParentIndexNumber,IndexNumber,SortName',
			SortOrder        => 'Ascending',
			Limit            => 500,
			Fields           => 'Artists,AlbumArtist',
		},
		cb  => sub { _trackMenuDone( $client, $cb, shift, $pt->{name} ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

# ---------------------------------------------------------------------------
# artists
# ---------------------------------------------------------------------------

sub _artistList {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{viewId},
			IncludeItemTypes => 'MusicArtist',
			Recursive        => 'true',
			SortBy           => 'SortName',
			SortOrder        => 'Ascending',
			Limit            => 500,
		},
		cb  => sub {
			my $res = shift;

			my @items;
			for my $artist ( @{ $res->{Items} || [] } ) {
				push @items, {
					name        => $artist->{Name},
					icon        => Plugins::Jellyfin::API->imageUrl( $artist->{Id}, 128 ),
					url         => \&_artistAlbums,
					passthrough => [ {
						artistId => $artist->{Id},
						viewId   => $pt->{viewId},
						name     => $artist->{Name},
					} ],
				};
			}

			$cb->( {
				name  => cstring( $client, 'PLUGIN_JELLYFIN_ARTISTS' ),
				items => \@items,
			} );
		},
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _artistAlbums {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{viewId},
			AlbumArtistIds   => $pt->{artistId},
			IncludeItemTypes => 'MusicAlbum',
			Recursive        => 'true',
			SortBy           => 'ProductionYear,SortName',
			SortOrder        => 'Ascending',
			Limit            => 300,
		},
		cb  => sub { _albumMenuDone( $client, $cb, shift ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

# ---------------------------------------------------------------------------
# genres
# ---------------------------------------------------------------------------

sub _genreList {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Genres',
		params => {
			userId   => Plugins::Jellyfin::API->userId(),
			ParentId => $pt->{viewId},
			SortBy   => 'SortName',
			SortOrder=> 'Ascending',
			Limit    => 300,
		},
		cb  => sub {
			my $res = shift;

			my @items;
			for my $genre ( @{ $res->{Items} || [] } ) {
				push @items, {
					name        => $genre->{Name},
					url         => \&_genreAlbums,
					passthrough => [ {
						viewId => $pt->{viewId},
						genre  => $genre->{Name},
					} ],
				};
			}

			$cb->( {
				name  => cstring( $client, 'PLUGIN_JELLYFIN_GENRES' ),
				items => \@items,
			} );
		},
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _genreAlbums {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{viewId},
			Genres           => $pt->{genre},
			IncludeItemTypes => 'MusicAlbum',
			Recursive        => 'true',
			SortBy           => 'SortName',
			SortOrder        => 'Ascending',
			Limit            => 300,
		},
		cb  => sub { _albumMenuDone( $client, $cb, shift ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

# ---------------------------------------------------------------------------
# songs / playlists / search
# ---------------------------------------------------------------------------

sub _songList {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			ParentId         => $pt->{viewId},
			IncludeItemTypes => 'Audio',
			Recursive        => 'true',
			SortBy           => 'AlbumArtist,Album,SortName',
			SortOrder        => 'Ascending',
			Limit            => 500,
			Fields           => 'Artists,AlbumArtist',
		},
		cb  => sub { _trackMenuDone( $client, $cb, shift, cstring( $client, 'PLUGIN_JELLYFIN_ALL_SONGS' ) ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _playlists {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			IncludeItemTypes => 'Playlist',
			Recursive        => 'true',
			SortBy           => 'SortName',
			Limit            => 200,
		},
		cb  => sub {
			my $res = shift;

			my @items;
			for my $playlist ( @{ $res->{Items} || [] } ) {
				push @items, {
					name        => $playlist->{Name},
					icon        => 'html/images/playlists.png',
					url         => \&_playlistItems,
					passthrough => [ {
						playlistId => $playlist->{Id},
						name       => $playlist->{Name},
					} ],
				};
			}

			$cb->( {
				name  => cstring( $client, 'PLUGIN_JELLYFIN_PLAYLISTS' ),
				items => \@items,
			} );
		},
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _playlistItems {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Playlists/' . $pt->{playlistId} . '/Items',
		params => {
			userId           => Plugins::Jellyfin::API->userId(),
			IncludeItemTypes => 'Audio',
			Fields           => 'Artists,AlbumArtist',
		},
		cb  => sub { _trackMenuDone( $client, $cb, shift, $pt->{name} ) },
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

sub _search {
	my ( $client, $cb, $args, $pt ) = @_;

	Plugins::Jellyfin::API->get(
		client => $client,
		path   => '/Users/{userId}/Items',
		params => {
			searchTerm       => $args->{search},
			IncludeItemTypes => 'Audio',
			Recursive        => 'true',
			Limit            => 100,
		},
		cb  => sub {
			my $res = shift;
			my @tracks = map { _trackItem( $client, $_ ) } @{ $res->{Items} || [] };
			push @tracks, { type => 'text', name => cstring( $client, 'EMPTY' ) } unless @tracks;
			$cb->( {
				name  => cstring( $client, 'PLUGIN_JELLYFIN_SEARCH' ),
				items => \@tracks,
			} );
		},
		err => sub { _errorMenu( $client, $cb, shift ) },
	);
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

sub _trackItem {
	my ( $client, $t ) = @_;

	my $secs = $t->{RunTimeTicks} ? $t->{RunTimeTicks} / 10_000_000 : undef;
	my $artist = $t->{AlbumArtist} || ( ref $t->{Artists} ? $t->{Artists}[0] : $t->{Artists} ) || '';

	return {
		type     => 'audio',
		name     => $t->{Name},
		title    => $t->{Name},
		artist   => $artist,
		album    => $t->{Album},
		duration => $secs,
		icon     => Plugins::Jellyfin::API->imageUrl( $t->{Id}, 128 ),
		cover    => Plugins::Jellyfin::API->imageUrl( $t->{Id}, 128 ),
		url      => Plugins::Jellyfin::API->streamUrl( $t->{Id} ),
		playall  => 1,
	};
}

sub _trackMenuDone {
	my ( $client, $cb, $res, $title ) = @_;

	my @tracks = map { _trackItem( $client, $_ ) } @{ $res->{Items} || [] };
	push @tracks, { type => 'text', name => cstring( $client, 'EMPTY' ) } unless @tracks;

	$cb->( {
		name  => $title,
		items => \@tracks,
	} );
}

sub _errorMenu {
	my ( $client, $cb, $error ) = @_;

	$cb->( {
		name  => $client->string('PLUGIN_JELLYFIN'),
		items => [ {
			type => 'text',
			name => cstring( $client, 'PLUGIN_JELLYFIN_ERROR', $error ),
		} ],
	} );
}

1;
