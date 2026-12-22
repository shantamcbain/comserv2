package Comserv::Controller::Admin::Theme;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Try::Tiny;
use File::Slurp;
use File::Path qw(make_path);
use Data::Dumper;
use Comserv::Util::Logging;
use JSON;

BEGIN { extends 'Catalyst::Controller'; }

# CA-20261205-26/27 (CWE-434): the only extensions a favicon upload may use. Both
# set_favicon() and set_domain_favicon() write under root/static, which the app serves from
# its own origin, so the client never gets to choose an arbitrary extension. 'svg' is allowed
# on purpose (favicons are commonly SVG) but it can carry <script>/event handlers.
my @FAVICON_EXTENSIONS = qw(ico png gif jpg jpeg svg webp);

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

# Utility methods (moved from ThemeUtils)

# Extract CSS variables from a CSS string
sub extract_css_variables {
    my ($self, $css_content) = @_;

    my %variables;

    # Match CSS variable declarations in the format: --variable-name: value;
    while ($css_content =~ /--([a-zA-Z0-9-]+)\s*:\s*([^;]+);/g) {
        my $name = $1;
        my $value = $2;
        $value =~ s/^\s+|\s+$//g; # Trim whitespace
        $variables{$name} = $value;
    }

    return \%variables;
}

# Merge CSS variables from multiple sources
sub merge_css_variables {
    my ($self, @variable_sets) = @_;

    my %merged;

    # Process each set of variables
    foreach my $vars (@variable_sets) {
        next unless $vars && ref($vars) eq 'HASH';

        # Add each variable to the merged set
        foreach my $key (keys %$vars) {
            $merged{$key} = $vars->{$key};
        }
    }

    return \%merged;
}

# Check if a color is dark (for determining text color)
sub is_dark_color {
    my ($self, $color) = @_;

    # Default to false if no color provided
    return 0 unless $color;

    # Handle hex colors
    if ($color =~ /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i) {
        my $r = hex($1);
        my $g = hex($2);
        my $b = hex($3);

        # Calculate perceived brightness (YIQ formula)
        my $brightness = (($r * 299) + ($g * 587) + ($b * 114)) / 1000;

        # Return true if the color is dark (brightness < 128)
        return $brightness < 128;
    }

    # Default to false for unknown color formats
    return 0;
}

# Authentication check at the beginning of each request
sub begin : Private {
    my ($self, $c) = @_;

    # Log that we've entered the begin method
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin', "***** ENTERED ADMIN/THEME BEGIN METHOD *****");

    # Add debug information to the stash
    $c->stash->{debug_info} = {
        user_exists => $c->user_exists ? 'Yes' : 'No',
        session_id => $c->sessionid,
        session_data => $c->session,
        roles => $c->session->{roles},
    };

    # Log the debug information
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin',
        "Debug info: " . Dumper($c->stash->{debug_info}));

    # Check if the user is logged in
    if (!$c->user_exists && !$c->session->{user_id}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin', "User not logged in, redirecting to login page");
        $c->flash->{error} = 'You must be logged in to access this page';
        $c->response->redirect($c->uri_for('/'));
        return 0; # Important: Return 0 to stop the request chain
    }

    # Check if the user has the admin role
    my $roles = $c->session->{roles};
    if (!defined $roles || ref $roles ne 'ARRAY' || !grep { $_ eq 'admin' } @$roles) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin',
            "User does not have admin role, redirecting to home page. Roles: " .
            (defined $roles ? (ref $roles eq 'ARRAY' ? join(", ", @$roles) : ref($roles)) : "undefined"));
        $c->flash->{error} = 'You do not have permission to access this page. Required role: admin.';
        $c->response->redirect($c->uri_for('/'));
        return 0; # Important: Return 0 to stop the request chain
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'begin', "User has admin role, proceeding with request");
    return 1; # Important: Return 1 to allow the request to proceed
}

# Theme management page
sub index :Path('/admin/theme') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
        "***** ENTERED ADMIN/THEME INDEX METHOD *****");

    my $site_name = $c->session->{SiteName} || 'bmast';
    my $site      = { id => 1, name => $site_name, description => 'Site managed by JSON configuration' };
    my $themes         = {};
    my @available_themes;
    my $site_favicon   = '';

    try {
        my $is_csc = (lc($site_name) eq 'csc') ? 1 : 0;

        $site->{theme} = $c->model('ThemeConfig')->get_site_theme($c, $site_name) || 'default';
        $themes        = $c->model('ThemeConfig')->get_all_themes($c) || {};
        $site_favicon  = $c->model('ThemeConfig')->get_site_favicon($c, $site_name) || '';

        if ($is_csc) {
            @available_themes = sort keys %$themes;
        } else {
            my $current_theme = $site->{theme};
            foreach my $tk (keys %$themes) {
                if ($tk eq $current_theme || $tk eq 'default' ||
                    $tk =~ /^generic/i    || $tk eq $site_name) {
                    push @available_themes, $tk;
                }
            }
            @available_themes = sort @available_themes;
        }

        $c->stash->{is_csc} = $is_csc;
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
            "Error loading theme data for site '$site_name': $_");
        $c->stash->{error_msg} = "An error occurred loading theme data. Please try again.";
    };

    my $req_host       = $c->req->uri->host;
    my $domain_favicons = {};
    try {
        $domain_favicons = $c->model('ThemeConfig')->get_theme_definitions($c)->{domain_favicons} || {};
    }
    catch { };

    $c->stash(
        site             => $site,
        sites            => [$site],
        available_themes => \@available_themes,
        themes           => $themes,
        theme_name       => $site->{theme} || 'default',
        site_favicon     => $site_favicon,
        req_host         => $req_host,
        domain_favicons  => $domain_favicons,
        template         => 'admin/theme/index.tt',
    );
}

# Update theme
sub update_theme :Path('/admin/theme/update') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_theme',
        "***** ENTERED ADMIN/THEME UPDATE_THEME METHOD *****");

    my $site_name = $c->session->{SiteName} || 'bmast';
    my $theme     = $c->request->params->{theme} || '';

    try {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_theme',
            "Updating theme for site '$site_name' to '$theme'");

        my $ok = $c->model('ThemeConfig')->set_site_theme($c, $site_name, $theme);

        if ($ok) {
            $c->model('ThemeConfig')->generate_all_theme_css($c);
            $c->flash->{message} = "Theme updated to '$theme' for site '$site_name'.";
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_theme',
                "set_site_theme returned false for site '$site_name' → '$theme'");
            $c->flash->{error} = "Could not save theme selection. Please check server logs.";
        }
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_theme',
            "Unexpected error updating theme for '$site_name': $_");
        $c->flash->{error} = "An unexpected error occurred updating the theme.";
    };

    $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
}

# Edit theme CSS
sub edit_css :Path('/admin/theme/edit') :Args(1) {
    my ($self, $c, $theme_name) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css', "Editing CSS for theme: $theme_name");

    my $theme_dir = $c->model('ThemeConfig')->get_theme_css_directory($c);
    my $css_file = "$theme_dir/$theme_name.css";

    if ($c->req->method eq 'POST') {
        my $css_content = $c->req->params->{css_content};
        try {
            write_file($css_file, $css_content);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css', "CSS file updated successfully for theme: $theme_name");
            $c->flash->{success} = 'CSS file updated successfully';
        } catch {
            $c->flash->{error} = "Error saving CSS: $_";
        };
    }

    my $css_content = -f $css_file ? read_file($css_file) : '';

    # Get theme data from the model
    my $theme_data = $c->model('ThemeConfig')->get_theme($c, $theme_name);
    my $theme_variables = $theme_data->{variables} || {};

    # If no variables were found, set an error
    if (scalar(keys %$theme_variables) == 0) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'edit_css',
            "No theme variables found for theme '$theme_name'");
        $theme_variables = { error => "No theme variables found for theme '$theme_name'" };
    }

    # Get list of available images
    my @image_dirs = ('BMaster', 'apis', 'csc', 'usbm');
    my %available_images;

    foreach my $dir (@image_dirs) {
        my $image_path = $c->path_to('root', 'static', 'images', $dir);
        if (-d $image_path) {
            my @images = glob("$image_path/*.{jpg,jpeg,png,gif}");
            $available_images{$dir} = [map { my $file = $_; $file =~ s/.*\/([^\/]+)$/$1/; $file } @images];
        }
    }

    # Log the variables for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css',
        "Theme variables: " . join(", ", keys %$theme_variables));

    # Log the theme data for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css',
        "Theme data keys: " . join(", ", keys %$theme_data));

    # Log the CSS content for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css',
        "CSS content length: " . length($css_content));

    # Log available images
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css',
        "Available image directories: " . join(", ", keys %available_images));

    $c->stash(
        template => 'admin/theme/edit_css.tt',
        css_content => $css_content,
        theme_name => $theme_name,
        theme_variables => $theme_variables,
        theme_data => $theme_data,
        available_images => \%available_images
    );
}

# Interactive CSS Editor - Enhanced real-time theme editing
sub edit_css_interactive :Path('/admin/theme/edit_css_interactive') :Args() {
    my ($self, $c, $theme_name) = @_;
    
    # If no theme name provided, use current site's theme
    if (!$theme_name) {
        my $site_name = $c->session->{SiteName} || 'bmast';
        $theme_name = $c->model('ThemeConfig')->get_site_theme($c, $site_name) || 'default';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive', 
            "No theme specified, using current site theme: $theme_name for site: $site_name");
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive', "Interactive editing CSS for theme: $theme_name");

    my $theme_dir = $c->model('ThemeConfig')->get_theme_css_directory($c);
    my $css_file = "$theme_dir/$theme_name.css";

    if ($c->req->method eq 'POST') {
        my $response_data = { success => 0 };
        
        try {
            # Handle theme variables update
            if (my $variables = $c->req->params->{variables}) {
                # Update theme definition with new variables
                my $theme_config = $c->model('ThemeConfig');
                my $theme_data = $theme_config->get_theme($c, $theme_name);
                
                if (ref $variables eq 'HASH') {
                    $theme_data->{variables} = { %{$theme_data->{variables} || {}}, %$variables };
                    $theme_config->save_theme($c, $theme_name, $theme_data);
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive', 
                        "Theme variables updated for: $theme_name");
                }
            }
            
            # Handle CSS content update
            if (defined $c->req->params->{css_content}) {
                my $css_content = $c->req->params->{css_content};
                write_file($css_file, $css_content);
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive', 
                    "CSS file updated successfully for theme: $theme_name");
            }
            
            $response_data->{success} = 1;
            $response_data->{message} = 'Theme updated successfully';
            
        } catch {
            $response_data->{error} = "Error saving theme: $_";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'edit_css_interactive', 
                "Error updating theme $theme_name: $_");
        };
        
        # Return JSON response for AJAX requests
        if ($c->req->header('Content-Type') && $c->req->header('Content-Type') =~ /application\/json/) {
            $c->response->content_type('application/json');
            $c->response->body(encode_json($response_data));
            return;
        }
        
        # Set flash message for regular form submissions
        if ($response_data->{success}) {
            $c->flash->{message} = $response_data->{message};
        } else {
            $c->flash->{error} = $response_data->{error};
        }
    }

    my $css_content = -f $css_file ? read_file($css_file) : '';

    # Get theme data from the model
    my $theme_data = $c->model('ThemeConfig')->get_theme($c, $theme_name);
    my $theme_variables = $theme_data->{variables} || {};

    # If no variables were found, use defaults
    if (scalar(keys %$theme_variables) == 0) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'edit_css_interactive',
            "No theme variables found for theme '$theme_name', using defaults");
        $theme_variables = {
            'background-color' => '#ffffff',
            'text-color' => '#000000',
            'primary-color' => '#007bff',
            'secondary-color' => '#6c757d',
            'accent-color' => '#fd7e14',
            'button-bg' => '#007bff',
            'button-text' => '#ffffff',
            'button-border' => '#007bff',
            'link-color' => '#007bff',
            'nav-bg' => '#f8f9fa',
            'nav-text' => '#000000',
            'border-color' => '#dee2e6',
            'success-color' => '#28a745',
            'warning-color' => '#ffc107',
            'body-font' => 'Arial, sans-serif',
            'header-font' => 'Georgia, serif',
            'font-size-base' => '16px',
            'font-size-small' => '14px',
            'font-size-large' => '20px'
        };
    }

    # Get list of available images
    my @image_dirs = ('BMaster', 'apis', 'csc', 'usbm');
    my %available_images;

    foreach my $dir (@image_dirs) {
        my $image_path = $c->path_to('root', 'static', 'images', $dir);
        if (-d $image_path) {
            my @images = glob("$image_path/*.{jpg,jpeg,png,gif}");
            $available_images{$dir} = [map { my $file = $_; $file =~ s/.*\/([^\/]+)$/$1/; $file } @images];
        }
    }

    # Log the variables for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive',
        "Theme variables: " . join(", ", keys %$theme_variables));

    # Log available images
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_css_interactive',
        "Available image directories: " . join(", ", keys %available_images));

    $c->stash(
        template => 'admin/theme/edit_css_interactive.tt',
        css_content => $css_content,
        theme_name => $theme_name,
        theme_variables => $theme_variables,
        theme_data => $theme_data,
        available_images => \%available_images
    );
}

# Create custom theme
sub create_custom_theme :Path('/admin/theme/create_custom') :Args(0) {
    my ($self, $c) = @_;

    # Log that we've entered the create_custom_theme method
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_custom_theme', "***** ENTERED ADMIN/THEME CREATE_CUSTOM_THEME METHOD *****");

    # Get parameters
    my $site_id = $c->request->params->{site_id};
    my $primary_color = $c->request->params->{primary_color};
    my $secondary_color = $c->request->params->{secondary_color};
    my $accent_color = $c->request->params->{accent_color};
    my $text_color = $c->request->params->{text_color};
    my $link_color = $c->request->params->{link_color};

    # Get site name from session or use a default
    my $site_name = $c->session->{SiteName} || 'bmast';

    # Create theme data
    my $theme_data = {
        name => "Custom Theme for $site_name",
        description => "Custom theme created for $site_name",
        variables => {
            "primary-color" => $primary_color,
            "secondary-color" => $secondary_color,
            "accent-color" => $accent_color,
            "text-color" => $text_color,
            "link-color" => $link_color,
            "link-hover-color" => $link_color,
            "background-color" => "#ffffff",
            "border-color" => $secondary_color,
            "table-header-bg" => $secondary_color,
            "warning-color" => "#ff0000",
            "success-color" => "#009900",
            "button-bg" => $primary_color,
            "button-text" => $text_color,
            "button-border" => $accent_color,
            "button-hover-bg" => $accent_color
        }
    };

    # Create the custom theme
    my $theme_name = lc($site_name) . '_custom';
    $theme_data->{name} = $theme_name;
    $theme_data->{display_name} = "Custom Theme for " . ucfirst($site_name);
    my $result = $c->model('ThemeConfig')->create_theme($c, $theme_data);

    if ($result) {
        # Set the site to use the new theme
        $c->model('ThemeConfig')->set_site_theme($c, $site_name, $theme_name);

        # Generate CSS files
        $c->model('ThemeConfig')->generate_all_theme_css($c);
        
        $c->flash->{message} = "Custom theme created successfully for $site_name";
    } else {
        $c->flash->{error} = "Error creating custom theme. Please check server logs for details.";
    }

    # Redirect back to theme index
    $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
    return;
}

# Update CSS for a theme
sub update_css :Path('/admin/theme/update_css') :Args(1) {
    my ($self, $c, $theme_name) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css', "Updating CSS for theme: $theme_name");

    # Get the CSS content from the form
    my $css_content = $c->req->params->{css_content};

    # Log the CSS content length for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
        "CSS content length: " . (defined $css_content ? length($css_content) : 'undefined'));

    # Get the theme directory
    my $theme_dir = $c->model('ThemeConfig')->get_theme_css_directory($c);
    my $css_file = "$theme_dir/$theme_name.css";

    # Log the file path for debugging
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
        "CSS file path: $css_file");

    # Make sure the theme directory exists
    unless (-d $theme_dir) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
            "Creating theme directory: $theme_dir");
        make_path($theme_dir);
    }

    # Save the CSS content
    try {
        # Write the CSS content to the file
        write_file($css_file, $css_content);

        # Log success
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
            "CSS file updated successfully for theme: $theme_name");

        # Set success message
        $c->flash->{message} = "CSS file updated successfully";

        # Also update the theme in the theme_definitions.json if needed
        my $theme = $c->model('ThemeConfig')->get_theme($c, $theme_name);
        if ($theme) {
            # Extract CSS variables from the CSS content
            my $css_variables = $self->extract_css_variables($css_content);

            # Log the extracted variables
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
                "Extracted " . scalar(keys %$css_variables) . " CSS variables from the content");

            # If we found variables, update the theme definition
            if (scalar(keys %$css_variables) > 0) {
                # Update the theme variables
                foreach my $var_name (keys %$css_variables) {
                    $theme->{variables}->{$var_name} = $css_variables->{$var_name};
                }

                # Save the updated theme
                my $result = $c->model('ThemeConfig')->update_theme($c, $theme_name, $theme);

                if ($result) {
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_css',
                        "Theme definition updated with CSS variables");
                } else {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_css',
                        "Failed to update theme definition with CSS variables");
                }
            }
        }
    } catch {
        # Log error
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_css',
            "Error saving CSS: $_");

        # Set error message
        $c->flash->{error} = "Error saving CSS: $_";
    };

    # Redirect back to the edit page
    $c->response->redirect($c->uri_for("/admin/theme/edit/" . $theme_name));
        $c->response->status(302);
        return;
}



# Create a brand-new theme (GET: show form, POST: save)
sub create_theme :Path('/admin/theme/create') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_theme',
        "***** ENTERED ADMIN/THEME CREATE_THEME METHOD *****");

    my $themes = $c->model('ThemeConfig')->get_all_themes($c);
    my @base_themes = sort keys %$themes;

    if ($c->req->method eq 'POST') {
        my $p = $c->req->params;

        my $theme_name    = lc($p->{theme_name} || '');
        $theme_name =~ s/[^a-z0-9_-]//g;

        unless ($theme_name) {
            $c->flash->{error} = "Theme name is required and must contain only letters, numbers, hyphens or underscores.";
            $c->response->redirect($c->uri_for("/admin/theme/create"));
        $c->response->status(302);
        return;
            return;
        }

        if (exists $themes->{$theme_name}) {
            $c->flash->{error} = "A theme named '$theme_name' already exists. Choose a different name.";
            $c->response->redirect($c->uri_for("/admin/theme/create"));
        $c->response->status(302);
        return;
            return;
        }

        my %variables = (
            'background-color' => $p->{'var-background-color'} || '#ffffff',
            'text-color'       => $p->{'var-text-color'}       || '#000000',
            'primary-color'    => $p->{'var-primary-color'}    || '#007bff',
            'secondary-color'  => $p->{'var-secondary-color'}  || '#6c757d',
            'accent-color'     => $p->{'var-accent-color'}     || '#fd7e14',
            'link-color'       => $p->{'var-link-color'}       || '#0000ff',
            'link-hover-color' => $p->{'var-link-hover-color'} || '#0000aa',
            'nav-bg'           => $p->{'var-nav-bg'}           || '#f8f9fa',
            'nav-text'         => $p->{'var-nav-text'}         || '#000000',
            'nav-hover-bg'     => $p->{'var-nav-hover-bg'}     || 'rgba(0,0,0,0.1)',
            'button-bg'        => $p->{'var-button-bg'}        || '#007bff',
            'button-text'      => $p->{'var-button-text'}      || '#ffffff',
            'button-border'    => $p->{'var-button-border'}    || '#007bff',
            'button-hover-bg'  => $p->{'var-button-hover-bg'}  || '#0056b3',
            'border-color'     => $p->{'var-border-color'}     || '#dee2e6',
            'table-header-bg'  => $p->{'var-table-header-bg'}  || '#f2f2f2',
            'success-color'    => $p->{'var-success-color'}    || '#28a745',
            'warning-color'    => $p->{'var-warning-color'}    || '#ffc107',
            'body-font'        => $p->{'var-body-font'}        || 'Verdana, Helvetica, sans-serif',
            'header-font'      => $p->{'var-header-font'}      || 'Verdana, Helvetica, sans-serif',
            'font-size-base'   => $p->{'var-font-size-base'}   || '16px',
            'font-size-small'  => $p->{'var-font-size-small'}  || '14px',
            'font-size-large'  => $p->{'var-font-size-large'}  || '20px',
        );

        my $result = $c->model('ThemeConfig')->create_theme($c, {
            name         => $theme_name,
            display_name => $p->{display_name} || ucfirst($theme_name),
            description  => $p->{description}  || "Custom theme",
            base_theme   => $p->{base_theme}   || '',
            variables    => \%variables,
        });

        if ($result) {
            $c->flash->{message} = "Theme '$theme_name' created successfully. You can now edit its CSS or assign it to a site.";
            $c->response->redirect($c->uri_for("/admin/theme/edit/" . $theme_name));
        $c->response->status(302);
        return;
        } else {
            $c->flash->{error} = "Error creating theme. Please check server logs.";
            $c->response->redirect($c->uri_for("/admin/theme/create"));
        $c->response->status(302);
        return;
        }
        return;
    }

    $c->stash(
        template    => 'admin/theme/create_theme.tt',
        base_themes => \@base_themes,
        themes      => $themes,
    );
}

# Theme details page
sub details :Path('/admin/theme/details') :Args(1) {
    my ($self, $c, $theme_name) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'details',
        "Showing details for theme: $theme_name");

    my ($theme_data, $css_exists) = ({}, 0);

    try {
        $theme_data = $c->model('ThemeConfig')->get_theme($c, $theme_name) || {};
        my $theme_dir = $c->model('ThemeConfig')->get_theme_css_directory($c);
        $css_exists   = -f "$theme_dir/$theme_name.css" ? 1 : 0;
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'details',
            "Error loading details for theme '$theme_name': $_");
        $c->stash->{error_msg} = "Could not load theme details.";
    };

    $c->stash(
        template   => 'admin/theme/details.tt',
        theme_name => $theme_name,
        theme_data => $theme_data,
        theme      => $theme_data,
        variables  => $theme_data->{variables} || {},
        css_exists => $css_exists,
    );
}

# Save individual CSS variables from the WYSIWYG inspector (AJAX endpoint)
sub save_variables :Path('/admin/theme/save_variables') :Args(1) {
    my ($self, $c, $theme_name) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'save_variables',
        "Saving CSS variables for theme: $theme_name");

    my ($result, $err_msg) = (0, '');
    my %variables;

    try {
        for my $key (keys %{$c->req->params}) {
            if ($key =~ /^var-(.+)$/) {
                $variables{$1} = $c->req->params->{$key};
            }
        }

        if (%variables) {
            my $theme_data = $c->model('ThemeConfig')->get_theme($c, $theme_name) || {};
            $theme_data->{variables} ||= {};
            %{ $theme_data->{variables} } = ( %{ $theme_data->{variables} }, %variables );
            $result = $c->model('ThemeConfig')->update_theme($c, $theme_name, $theme_data);
            if ($result) {
                $c->model('ThemeConfig')->_write_theme_css($c, $theme_name, $theme_data);
            } else {
                $err_msg = "Model returned failure saving variables.";
            }
        } else {
            $err_msg = "No variables provided.";
        }
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save_variables',
            "Error saving variables for theme '$theme_name': $_");
        $err_msg = "Server error: $_";
    };

    $c->response->content_type('application/json');
    $c->response->body(encode_json({
        success => $result ? 1 : 0,
        message => $result
            ? "Saved " . scalar(keys %variables) . " variable(s) to '$theme_name'."
            : ($err_msg || "Error saving variables."),
    }));
}

# Upload / set favicon for the current site
sub set_favicon :Path('/admin/theme/set_favicon') :Args(0) {
    my ($self, $c) = @_;

    my $site_name = $c->session->{SiteName} || 'bmast';

    if ($c->req->method eq 'POST') {
        my $upload = $c->req->upload('favicon_file');

        if ($upload) {
            my $favicon_dir  = $c->path_to('root', 'static', 'images', 'favicons');
            File::Path::make_path($favicon_dir) unless -d $favicon_dir;

            # CA-20261205-26 (CWE-434): the site component lands in a filename, so it
            # must not be able to carry '/', '..' or anything outside [a-z0-9_-].
            # Cap at 40 chars to keep the name inside filesystem limits.
            my $site_slug = lc($site_name // '');
            $site_slug =~ s/[^a-z0-9_-]//g;
            $site_slug = substr($site_slug, 0, 40);

            unless ($site_slug) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_favicon',
                    "Refused favicon upload: SiteName '$site_name' has no usable [a-z0-9_-] characters");
                $c->flash->{error} = "Cannot save favicon: the site name is not valid for a filename.";
                $c->response->redirect($c->uri_for("/admin/theme"));
                $c->response->status(302);
                return;
            }

            # CA-20261205-27 (CWE-434): the extension comes from the client, so it is
            # whitelisted by _favicon_extension() - the single place that decides what may
            # be written under root/static (served from the app origin).
            my $ext = $self->_favicon_extension($c, $upload, 'set_favicon');

            unless (defined $ext) {
                $c->flash->{error} = "Favicon must be one of: ico, png, gif, jpg, jpeg, svg, webp.";
                $c->response->redirect($c->uri_for("/admin/theme"));
                $c->response->status(302);
                return;
            }

            my $filename = "${site_slug}_favicon.$ext";
            my $dest     = "$favicon_dir/$filename";

            try {
                $upload->copy_to($dest);
                my $favicon_url = "/static/images/favicons/$filename";
                $c->model('ThemeConfig')->set_site_favicon($c, $site_name, $favicon_url);
                $c->stash->{site_favicon} = $favicon_url;

                # Drop the previous favicon if it used another extension, so the static
                # dir does not accumulate. Only names we would have written ourselves
                # (same sanitised slug, same whitelist) are considered, so the path
                # always stays directly inside $favicon_dir.
                for my $old_ext (@FAVICON_EXTENSIONS) {
                    next if $old_ext eq $ext;
                    my $old_path = "$favicon_dir/${site_slug}_favicon.$old_ext";
                    next unless -f $old_path;
                    unlink $old_path
                        or $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'set_favicon',
                            "Could not remove old favicon '$old_path': $!");
                }

                $c->flash->{message} = "Favicon updated successfully for '$site_name'.";
            }

            catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_favicon',
                    "Error saving uploaded favicon for '$site_name': $_");
                $c->flash->{error} = "Error saving favicon file.";
            };
        } elsif (my $favicon_url = $c->req->params->{favicon_url}) {
            $favicon_url =~ s/[<>"']//g;
            try {
                $c->model('ThemeConfig')->set_site_favicon($c, $site_name, $favicon_url);
                $c->flash->{message} = "Favicon URL set to '$favicon_url' for $site_name.";
            }
            catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_favicon',
                    "Error setting favicon URL for '$site_name': $_");
                $c->flash->{error} = "Could not save favicon URL.";
            };
        } else {
            $c->flash->{error} = "No favicon file or URL provided.";
        }
    }

    $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
}

# Set a custom favicon for a specific domain hostname
# CA-20261205-26/27 (CWE-434): both favicon uploads write into root/static, which the app
# serves from its own origin. The extension comes from the client, so it is decided here and
# nowhere else. 'svg' is allowed on purpose (favicons are commonly SVG) but it can carry
# <script>/event handlers - do not extend this list without that in mind.
# Returns the lower-cased extension, or undef when the upload may not be stored.
sub _favicon_extension {
    my ($self, $c, $upload, $context) = @_;
    return undef unless $upload;    # no file posted: nothing may be written
    my %allowed = map { $_ => 1 } @FAVICON_EXTENSIONS;
    my $ext = ($upload && $upload->filename && $upload->filename =~ /\.(\w+)$/) ? lc($1) : 'ico';
    return $ext if $allowed{$ext};
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, $context,
        "Refused favicon upload: extension '$ext' is not allowed (filename '"
        . (($upload && $upload->filename) // '') . "')");
    return undef;
}

sub set_domain_favicon :Path('/admin/theme/set_domain_favicon') :Args(0) {
    my ($self, $c) = @_;

    if ($c->req->method eq 'POST') {
        my $domain      = $c->req->params->{domain} || '';
        my $favicon_url = $c->req->params->{favicon_url} || '';
        my $upload      = $c->req->upload('favicon_file');

        $domain =~ s/[<>"'\s]//g;

        unless ($domain) {
            $c->flash->{error} = "Domain name is required.";
            $c->response->redirect($c->uri_for("/admin/theme"));
            return;
        }

        if ($upload) {
            my $favicon_dir = $c->path_to('root', 'static', 'images', 'favicons');
            File::Path::make_path($favicon_dir) unless -d $favicon_dir;
            # Same whitelist as set_favicon(): one place decides the extension.
            my $ext = $self->_favicon_extension($c, $upload, 'set_domain_favicon');
            unless (defined $ext) {
                $c->flash->{error} = "Favicon must be one of: ico, png, gif, jpg, jpeg, svg, webp.";
                $c->response->redirect($c->uri_for("/admin/theme"));
                return;
            }
            my $filename = lc($domain) . '_domain_favicon.' . $ext;
            $filename    =~ s/[^\w._-]/_/g;
            my $dest     = "$favicon_dir/$filename";
            try {
                $upload->copy_to($dest);
                $favicon_url = "/static/images/favicons/$filename";
                $c->model('ThemeConfig')->set_domain_favicon($c, $domain, $favicon_url);
                $c->flash->{message} = "Domain favicon set for '$domain'.";
            }
            catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_domain_favicon',
                    "Error saving favicon for domain '$domain': $_");
                $c->flash->{error} = "Error saving favicon file.";
            };
        } elsif ($favicon_url) {
            $favicon_url =~ s/[<>"']//g;
            try {
                $c->model('ThemeConfig')->set_domain_favicon($c, $domain, $favicon_url);
                $c->flash->{message} = "Domain favicon URL set for '$domain'.";
            }
            catch {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'set_domain_favicon',
                    "Error setting favicon URL for domain '$domain': $_");
                $c->flash->{error} = "Could not save domain favicon URL.";
            };
        } else {
            $c->flash->{error} = "No favicon file or URL provided.";
        }
    }

    $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
}

# Import a theme from a JSON file or pasted JSON
sub import_theme :Path('/admin/theme/import') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'import_theme',
        "***** ENTERED ADMIN/THEME IMPORT_THEME METHOD *****");

    if ($c->req->method eq 'POST') {
        my $json_text = '';

        if (my $upload = $c->req->upload('theme_file')) {
            $json_text = $upload->slurp;
        } elsif ($c->req->params->{theme_json}) {
            $json_text = $c->req->params->{theme_json};
        }

        unless ($json_text) {
            $c->flash->{error} = "No theme data provided. Upload a JSON file or paste JSON.";
            $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
    return;
            return;
        }

        my $imported;
        try {
            $imported = decode_json($json_text);
        }
        catch {
            $c->flash->{error} = "Invalid JSON: $_";
            $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
    return;
            return;
        };

        # Support both a single theme object {name, variables, ...}
        # and a full definitions export {themes: {...}}
        my @results;
        my $themes_to_import = {};

        if (ref $imported eq 'HASH' && $imported->{themes}) {
            $themes_to_import = $imported->{themes};
        } elsif (ref $imported eq 'HASH' && $imported->{variables}) {
            my $name = lc($imported->{name} || 'imported');
            $name =~ s/[^a-z0-9_-]//g;
            $themes_to_import->{$name} = $imported;
        } else {
            $c->flash->{error} = "Unrecognised theme format. Expected {themes:{...}} or {name:..., variables:{...}}.";
            $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
    return;
            return;
        }

        my $existing = $c->model('ThemeConfig')->get_all_themes($c);
        foreach my $tname (keys %$themes_to_import) {
            my $tdata = $themes_to_import->{$tname};
            if (exists $existing->{$tname}) {
                push @results, "Skipped '$tname' — already exists (use Edit to update).";
                next;
            }
            my $ok = $c->model('ThemeConfig')->create_theme($c, {
                name         => $tname,
                display_name => $tdata->{name}         || ucfirst($tname),
                description  => $tdata->{description}  || "Imported theme",
                variables    => $tdata->{variables}    || {},
            });
            push @results, $ok ? "Imported '$tname' successfully." : "Error importing '$tname'.";
        }

        $c->flash->{message} = join(" | ", @results);
        $c->response->redirect($c->uri_for("/admin/theme"));
    $c->response->status(302);
    return;
        return;
    }

    $c->stash(template => 'admin/theme/import_theme.tt');
}

# Export a single theme as JSON (downloadable)
sub export_theme :Path('/admin/theme/export') :Args(1) {
    my ($self, $c, $theme_name) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'export_theme',
        "Exporting theme: $theme_name");

    try {
        my $theme_data = $c->model('ThemeConfig')->get_theme($c, $theme_name) || {};
        my $export = {
            name        => $theme_data->{name}        || ucfirst($theme_name),
            description => $theme_data->{description} || '',
            variables   => $theme_data->{variables}   || {},
        };
        $c->response->content_type('application/json');
        $c->response->header('Content-Disposition' => "attachment; filename=\"theme-$theme_name.json\"");
        $c->response->body(encode_json($export));
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'export_theme',
            "Error exporting theme '$theme_name': $_");
        $c->response->content_type('application/json');
        $c->response->status(500);
        $c->response->body(encode_json({ error => "Could not export theme '$theme_name'." }));
    };
}

# Add a compatibility method to handle old URLs
sub legacy_redirect :Path('/themeadmin') :Args {
    my ($self, $c, @args) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'legacy_redirect',
        "Redirecting legacy theme URL: /themeadmin/" . join('/', @args));

    my $new_path = '/admin/theme';

    if (@args) {
        if ($args[0] eq 'update_theme') {
            $new_path = '/admin/theme/update';
        }
        elsif ($args[0] eq 'edit_theme_css' && $args[1]) {
            $new_path = '/admin/theme/edit/' . $args[1];
        }
        elsif ($args[0] eq 'wysiwyg_editor' && $args[1]) {
            $new_path = '/admin/theme/edit/' . $args[1];
        }
    }

    $c->response->redirect($c->uri_for($new_path));
    return;
}

# List images in /static/images/ for the background image picker (AJAX)
sub list_images :Path('/admin/theme/list_images') :Args(0) {
    my ($self, $c) = @_;

    my @images;

    try {
        my $img_root = $c->path_to('root', 'static', 'images');
        if (-d $img_root) {
            require File::Find;
            File::Find::find(sub {
                return unless /\.(png|jpe?g|gif|svg|webp|ico)$/i;
                my $full = $File::Find::name;
                (my $rel = $full) =~ s{^\Q$img_root\E/?}{/static/images/};
                push @images, $rel;
            }, "$img_root");
        }
        @images = sort @images;
    }
    catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'list_images',
            "Error scanning images directory: $_");
    };

    $c->response->content_type('application/json');
    $c->response->body(encode_json({ images => \@images }));
}

__PACKAGE__->meta->make_immutable;
1;