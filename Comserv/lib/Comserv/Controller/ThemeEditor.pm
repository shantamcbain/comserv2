package Comserv::Controller::ThemeEditor;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

BEGIN { extends 'Catalyst::Controller'; }

use JSON;
use File::Slurp;
use Try::Tiny;
use Comserv::Util::AdminAuth;

sub edit : Local {
    my ( $self, $c ) = @_;

    # Theme definitions live on disk. Same admin-only gate as ThemeAdmin.
    # Public theme CSS is served elsewhere and is not touched here.
    unless (Comserv::Util::AdminAuth->new->session_has_any_role($c, 'admin')) {
        if ($c->session->{username}) {
            $c->response->status(403);
            $c->response->content_type('text/plain; charset=utf-8');
            $c->response->body('Access denied. Admin privileges required.');
        } else {
            $c->response->redirect($c->uri_for('/user/login', {
                return_to => $c->uri_for('/themeeditor/edit'),
            }));
        }
        return;
    }

    # Use the canonical theme_definitions.json location in static/config
    my $json_file = $c->model('ThemeConfig')->get_theme_definitions_path($c);

    my $theme_data = {};
    if (-e $json_file) {
        try {
            my $json_text = read_file($json_file);
            $theme_data = decode_json($json_text);
            # If the JSON has a "themes" wrapper, unwrap it
            $theme_data = $theme_data->{themes} if exists $theme_data->{themes};
        }
        catch {
            $c->log->error("Failed to load theme definitions: $_");
        };
    }

    $c->stash->{theme_data} = $theme_data;
    $c->stash->{template} = 'theme_editor/edit.tt2';
}

__PACKAGE__->meta->make_immutable;

1;
