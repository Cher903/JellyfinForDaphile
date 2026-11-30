package Slim::Plugin::Jellyfin::Settings;

# Web UI settings page for the Jellyfin plugin
# (LMS web UI -> Settings -> Advanced -> Jellyfin)

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Cache;
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.jellyfin');

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_JELLYFIN');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/Jellyfin/settings/basic.html');
}

sub prefs {
	return ( $prefs, qw(serverurl username password apikey bitrate) );
}

sub handler {
	my ( $class, $client, $params, $callback, @args ) = @_;

	# if credentials changed, drop the cached token so it is re-acquired
	if ( $params->{saveSettings} ) {
		my $cache = Slim::Utils::Cache->new();
		$cache->remove('jellyfin_token');
		$cache->remove('jellyfin_user_id');
	}

	my $body = $class->SUPER::handler( $client, $params );

	return $callback->( $client, $params, $body, @args ) if defined $callback;
	return $body;
}

1;
