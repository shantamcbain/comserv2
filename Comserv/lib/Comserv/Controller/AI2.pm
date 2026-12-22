package Comserv::Controller::AI2;

use Moose;
use utf8;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

use Try::Tiny;
use JSON;
use File::Spec;
use File::Path qw(make_path);
use Comserv::Util::EditorFile;
use Comserv::Util::Handoffs;
use DateTime;

use Comserv::Util::Logging;
use Comserv::Util::ModelCatalog;
use Comserv::Util::AdminAuth;
use Comserv::Util::Git;
use Comserv::Util::SystemInfo;
use Comserv::Util::AI::ModelChains;
use Time::HiRes ();

BEGIN { extends 'Catalyst::Controller' }

__PACKAGE__->config(namespace => 'ai2');

# ===================================================================
# AI2 Controller - Clean, thin HTTP layer
# All business logic delegated to Model::AI2::*
# ===================================================================

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

# Editor actions only. Checked against every public action in this file.
# There is no history, conversations, or widgets action. The right_dock_*
# panels are the editor widgets and are on this list. Member chat, catalogs,
# voice, and /ai2/action are not. A new member action is not locked out.
# A new editor action must be added here and must call _ai2_require_editor_role.
#
# Not on this list, own checks stay in force:
#   editing_widget_popup  redirects anonymous browsers to login, then the role check
#   action                AI2::Actions::perform refuses guests
#   usage_live            session user_id, or a LAN address
#   diagnostics           session username, or a LAN address
#   test_model            session username required
sub auto :Private {
    my ($self, $c) = @_;
    my $name = '';
    $name = $c->action->name if $c->can('action') && $c->action && $c->action->can('name');
    my %editor_action = map { $_ => 1 } qw(
        right_dock_panel right_dock_project right_dock_commit
        right_dock_terminal right_dock_settings
        load_file file_checksum save_file create_file apply_edits
        git_status file_diff file_tree
        handoffs handoffs_open
        git_worktrees git_create_worktree
        hermes_run hermes_start_desktop
    );
    return 1 unless $editor_action{$name};
    return $self->_ai2_require_editor_role($c);
}

# Thin index action example
sub index :Path :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'ai2_index', "AI2 interface accessed");

    $c->stash(
        template => 'ai/index.tt',  # reuse or create ai2/index.tt later
        page_title => 'AI Assistant (New)',
        # minimal stash - let Model provide data
    );
}

# Example thin models action
sub models :Local :Args(0) {
    my ($self, $c) = @_;

    my $models_data = $c->model('AI2')->get_available_models($c);

    $c->stash(
        template    => 'ai/models.tt',
        models_data => $models_data,
        page_title  => 'AI Models Management',
    );
}

# Add more thin actions as needed (chat, sync, etc.)

# JSON provider catalog for the chat widget. Returns the v1-compatible
# `providers` shape that local-chat.js consumes, sourced from the v2 Router
# (Ollama + Grok + OpenRouter + any keyed OpenAI-compatible service). This is
# what makes admin users see ALL available models in the chat dropdown.
sub providers :Local :Args(0) {
    my ($self, $c) = @_;

    my $roles = $c->session->{roles} || [];
    $roles = [split(/\s*,\s*/, $roles)] unless ref $roles;
    my $is_admin = Comserv::Util::ModelCatalog->can_select_model($c);
    my $is_guest = Comserv::Util::ModelCatalog->is_guest_tier($c);
    my $role_tier = Comserv::Util::ModelCatalog->_role_tier($c);

    # Role-scoped: guests/members see only their tier (free OpenRouter +
    # Ollama for guests; +cheap/mid for members). Admin sees everything.
    # The shared ModelCatalog is the single source of truth for the tier
    # filter, so this endpoint can never leak the full list to a guest.
    # Refresh the live catalog once per session when this endpoint is hit;
    # ordinary page loads use the cheap default cache.
    my $catalog = try {
        Comserv::Util::ModelCatalog->refresh($c, once_per_session => 1);
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'ai2_providers', "Live catalog refresh failed: $_");
        Comserv::Util::ModelCatalog->catalog($c);
    };
    $catalog ||= [];

    # AIMPS W1.1: page-class shortlist via Router (not a per-action array).
    my $page = $c->req->param('page') || $c->req->param('surface') || '';
    unless (length $page) {
        my $ref = $c->req->referer || $c->req->header('Referer') || $c->req->path || '';
        $page = try {
            my $r = $c->model('AI2::Router');
            $r && $r->can('infer_page') ? $r->infer_page($ref) : 'chat';
        } catch { 'chat' };
    }
    $catalog = try {
        Comserv::Util::ModelCatalog->shortlist($c, page => $page);
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'ai2_providers', "Shortlist failed: $_");
        $catalog;
    };
    $c->stash->{ai_chat_page} = $page;

    # Group flattened catalog (each: value, label, provider, local, free, ...)
    # into providers[]. The JS consumes either value (provider|model) or id.
    my %by_service;
    for my $m (@$catalog) {
        next unless $m && ref($m) eq 'HASH';
        next if $m->{disabled} || $m->{needs_key} || $m->{unreachable};
        my $svc = $m->{provider} || 'unknown';
        my $id  = $m->{value}    || $m->{name} || '';
        next unless length $id;
        $by_service{$svc} ||= { service => $svc, models => [], name => ucfirst($svc) };
        push @{ $by_service{$svc}{models} }, {
            id              => $id,
            label           => $m->{label} // $id,
            unreachable     => $m->{unreachable} ? 1 : 0,
            local           => $m->{local}     ? 1 : 0,
            # price_known tells the client whether these numbers are real.
            # When absent/0 the client must NOT render "$0.00 — free"
            # (x.AI publishes no pricing; see Grok.pm %XAI_PRICING).
            price_prompt     => $m->{price_prompt},
            price_completion => $m->{price_completion},
            price_known      => ( exists $m->{price_known} && defined $m->{price_known} )
                                ? ( $m->{price_known} ? 1 : 0 ) : 1,
            price_tier      => $m->{price_tier},
            coding_chain    => $m->{in_coding_chain} ? 1 : 0,
        };
    }

    my @providers = values %by_service;

    # Ollama gets a friendly name + active host hint for the admin switcher.
    for my $p (@providers) {
        if ($p->{service} eq 'ollama') {
            $p->{name}       = 'Ollama (Local AI)';
            $p->{active_host}= do {
                my ($h) = $c->model('AI2::Provider::Ollama')->resolve_host($c);
                $h;
            };
        }
        elsif ($p->{service} eq 'supergrok') {
            $p->{name} = 'SuperGrok (prepaid)';
        }
        elsif ($p->{service} eq 'grok') {
            $p->{name} = 'xAI (Grok)';
        }
    }

    # Prime the shared catalog cache from the catalog we just built, so every
    # other surface (Root auto -> stash -> ai/model_select.tt) reuses it instead
    # of hitting the provider APIs again. Single source of truth lives in
    # Comserv::Util::ModelCatalog.
    # NOTE: ModelCatalog->refresh() already keeps the cache current; prime() is
    # only useful when we have the RAW Router shape. The flattened catalog
    # returned by refresh() is the wrong shape for prime(), so skip it here.
    # eval { Comserv::Util::ModelCatalog->prime($c, $catalog); };

    my $model_count = 0;
    $model_count += @{ $_->{models} || [] } for @providers;
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success           => 1,
        providers         => \@providers,
        page              => $page,
        page_class        => (eval {
            my $r = $c->model('AI2::Router');
            $r && $r->can('page_class_for') ? $r->page_class_for($page) : '';
        } || ''),
        model_count       => $model_count,
        is_admin          => $is_admin ? 1 : 0,
        can_select_model  => $is_admin ? 1 : 0,
        can_access_history=> $is_admin ? 1 : 0,
        is_guest          => $is_guest ? 1 : 0,
        role_tier         => $role_tier,
        username          => $c->session->{username} || 'Guest',
    }));
}


# GET /ai2/agents — role-filtered agent catalog (AF-10).
# Guests and members get only the agents they may use, with no system prompts
# and no staff-only URLs. Admins and developers get the full list. The file
# itself lives in config/agents.json and is not served under /static.
sub agents :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    # Role-specific body. A shared or browser cache must not reuse a guest
    # list after login, or an admin list for a later guest.
    $c->response->header('Cache-Control' => 'private, no-store');
    my $data = eval { Comserv::Util::ModelCatalog->agents_for_role($c) };
    if ($@ || !$data) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_agents', "agents_for_role failed: $@");
        $c->response->body(encode_json({ success => 0, agents => {} }));
        return;
    }
    $c->response->body(encode_json({ success => 1, %$data }));
}

# PyCharm-like AI Code Editor popup (new clean system)
sub editing_widget_popup :Local :Args(0) {
    my ($self, $c) = @_;
    # Anonymous browsers go to login. A logged-in wrong role stays 403.
    # Admin or developer only, same guard as load_file/save_file. The
    # content-editor and helpdesk roles are not enough (Shanta's rule).
    unless ($c->session->{username}) {
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }
    return unless $self->_ai2_require_editor_role($c);

    # Verify development environment - same as AI.pm
    unless ($self->_is_dev_mode($c)) {
        $c->res->status(403);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => 'The AI Code Editor is only available on development workstations.' }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'ai2_editing_widget_popup', "AI2 code editor popup opened");

    my $router = eval { $c->model('AI2::Router') } || undef;

    # select_best_model returns [$model,$prov]; coerce to a plain string for TT/JS.
    #
    # PERF (todo #2739): this used to run the FULL Router inline, including the
    # optional local Ollama LLM classifier inside classify_prompt_for_routing —
    # a blocking /api/chat generate with a 120s (warm) / 480s (cold) timeout. On
    # 2026-11-15 that held the popup for 152s (log: ollama_resolve_host, then
    # silence, then Router.pm:483). Nothing in the template consumes
    # selected_model: #model-select is populated client-side by
    # ComservChat.modelSelect.init from /ai2/providers. So:
    #   * serve the per-session cached choice when we have one (instant),
    #   * otherwise resolve once with a hard 3s budget and no LLM classifier,
    #   * fall back to the head of the coding chain (a real coding model, never
    #     a small vision model) and let JS refresh the list after load.
    my $t_sel_start = Time::HiRes::time();
    my $selected_model = $c->session->{ai2_editor_model} || '';
    my $sel_source = 'session-cache';
    # A cached weak model (vision-only / sub-7B) is stale garbage for a code
    # editor — the cache was filled before the Hermes chain existed (todo #2564:
    # sessions were stuck on ollama|qwen2.5vl:3b). Drop it and resolve again.
    if (length $selected_model && !ref $selected_model) {
        require Comserv::Model::AI2::ModelPick;
        if (Comserv::Model::AI2::ModelPick->is_weak_for_coding($selected_model)) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
                'ai2_editor_model', "dropping cached weak model '$selected_model' (not fit for code); re-resolving");
            delete $c->session->{ai2_editor_model};
            $selected_model = '';
        }
    }
    unless (length $selected_model && !ref $selected_model) {
        $selected_model = '';
        $sel_source = 'router';
        my $timed_out = 0;
        my $picked;
        if ($router) {
            # Alarm guards the whole call: a hung provider/DB/Ollama generate must
            # never hold a page render. Alarm is cleared in every path.
            eval {
                local $SIG{ALRM} = sub { die "ai2_editor_model_timeout\n" };
                alarm 3;
                $picked = $router->select_best_model(
                    $c,
                    agent_id        => 'code',
                    no_llm_classify => 1,     # no blocking local generate on a page load
                );
                alarm 0;
                1;
            };
            alarm 0;   # belt and braces: never leave a pending alarm behind
            if ($@) {
                $timed_out = ($@ =~ /ai2_editor_model_timeout/) ? 1 : 0;
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                    'ai2_editor_model',
                    'select_best_model failed' . ($timed_out ? ' (3s budget exceeded)' : '')
                    . ': ' . substr($@ =~ s/\s+$//r, 0, 200));
                $picked = undef;
            }
        }
        if (ref $picked eq 'ARRAY') {
            my ($model, $prov) = @$picked;
            $selected_model = (defined $prov && length $prov && defined $model && length $model)
                ? "$prov|$model"
                : (defined $model && length $model ? $model : '');
        } elsif (defined $picked && !ref $picked) {
            $selected_model = $picked;
        }
        # Last-good fallback: head of the coding chain. Reuses the same chain
        # loader the Router uses, so it follows data/ai_model_chains.json (no
        # hardcoded slug, no small vision model).
        unless (length $selected_model) {
            $sel_source = 'coding-chain-fallback';
            my $ld = eval { Comserv::Util::AI::ModelChains->load($c) };
            my @chain = eval { Comserv::Util::AI::ModelChains->chain($ld, 'coding') };
            ($selected_model) = grep { defined && length && !/^ollama\|auto$/ } @chain;
        }
        $selected_model = 'grok-beta' unless defined $selected_model && length $selected_model;
        # Cache only a real Router/chain answer, never a placeholder.
        $c->session->{ai2_editor_model} = $selected_model if $sel_source ne 'router'
            || $selected_model ne 'grok-beta';
    }
    $selected_model = 'grok-beta' if ref($selected_model);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'ai2_editor_model',
        sprintf('model=%s source=%s elapsed=%.0fms', $selected_model, $sel_source,
            (Time::HiRes::time() - $t_sel_start) * 1000));
    # Model <select> is filled by ComservChat.modelSelect.init from catalog — do not
    # stash hashrefs (TT [% m | html %] → HASH(0x…)). Empty list keeps TT safe.
    my $recommended_models = [];
    my $branches = $router ? $router->get_available_branches($c) : ['main','ai2-refactor','feature/ai2-popup'];
    $branches = [] unless $branches && ref $branches eq 'ARRAY';

    # Live checkout branch for THIS process (e.g. aisystem on :4006) — never hardcode main.
    my $git = eval { Comserv::Util::Git->new(logging => $self->logging) };
    my $current_branch = ($git ? eval { $git->get_current_branch($c) } : '') // '';
    $current_branch = '' unless defined $current_branch;
    $current_branch = '' if $current_branch eq 'unknown';
    # Ensure current branch appears in the dropdown even if the branch list omitted it.
    if (length $current_branch && !grep { $_ eq $current_branch } @$branches) {
        unshift @$branches, $current_branch;
    }
    # Sort: current first, then alphabetically
    if (length $current_branch) {
        @$branches = sort {
            $a eq $current_branch ? -1 : $b eq $current_branch ? 1 : $a cmp $b
        } @$branches;
    } else {
        @$branches = sort { $a cmp $b } @$branches;
        $current_branch = $branches->[0] // 'main';
    }

    # Accept optional file path to load on open
    my $file_to_load = $c->req->param('file') || '';

    $c->stash(
        template            => 'ai2/editor/editing_widget_popup.tt',
        selected_model      => $selected_model,
        recommended_models  => $recommended_models,
        branches            => $branches,
        current_branch      => $current_branch,
        no_wrapper          => 1,
        ai_popup_mode       => 1,   # triggers conditional loading of ai2editor/*.js in js_load.tt
        show_ai2_editor     => 1,
        file_to_load        => $file_to_load,
    );
    # Catalyst will render the fragment into the dialog
}

# Right-side docked editor panels (PyCharm-style tool windows)
sub right_dock_panel :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);
    $c->stash(template => 'ai2/editor/right_dock_panel.tt', no_wrapper => 1);
}
sub right_dock_project :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);
    $c->stash(template => 'ai2/editor/right_dock_project.tt', no_wrapper => 1);
}
sub right_dock_commit :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);
    $c->stash(template => 'ai2/editor/right_dock_commit.tt', no_wrapper => 1);
}
sub right_dock_terminal :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);
    $c->stash(template => 'ai2/editor/right_dock_terminal.tt', no_wrapper => 1);
}
sub right_dock_settings :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);
    $c->stash(template => 'ai2/editor/right_dock_settings.tt', no_wrapper => 1);
}

# -------------------------------------------------------------------
# Secure file loading for the AI2 editor
# -------------------------------------------------------------------

# GET /ai2/load_file?path=...
sub load_file :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);

    my $rel_path = $c->req->param('path') || '';
    my $ef       = Comserv::Util::EditorFile->new($c);
    my $result   = $ef->read_file($c, $rel_path);

    if ($result->{error}) {
        my $status = $result->{error} eq 'Forbidden' ? 403 : 404;
        $c->res->status($status);
        $c->res->body($result->{error});
        return;
    }

    $c->res->content_type('application/json');
    $c->res->body(encode_json($result));
}

# GET /ai2/file_checksum?path=...
sub file_checksum :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);

    my $rel_path = $c->req->param('path') || '';
    my $root     = $c->path_to('');
    my $full     = $root->file($rel_path)->absolute;

    unless ($full =~ /^\Q$root\E/) {
        $c->res->status(403);
        $c->res->body('Forbidden');
        return;
    }
    unless (-e $full) {
        $c->res->status(404);
        $c->res->body('Not found');
        return;
    }

    my $mtime = (stat($full))[9];

    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        path  => "$full",
        mtime => $mtime,
    }));
}

# -------------------------------------------------------------------
# Secure file saving for the AI2 editor
# -------------------------------------------------------------------

# POST /ai2/save_file
sub save_file :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);

    $c->res->content_type('application/json');

    my $body;
    try {
        my $body_fh = $c->req->body;
        my $json_text = $body_fh ? do { local $/; <$body_fh> } : '';
        $body = decode_json($json_text || '{}');
    } catch {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid JSON' }));
        return;
    };

    my $rel_path = $body->{path} || '';
    my $content  = $body->{content};

    my $ef     = Comserv::Util::EditorFile->new($c);
    my %guard  = (confirm_shrink => ($body->{confirm_shrink} ? 1 : 0), ack_insecure_tls => ($body->{ack_insecure_tls} ? 1 : 0));
    my $result = $ef->write_file($c, $rel_path, $content, %guard);
    $self->_ai2_log_editor_write($c, 'save_file', $rel_path, $result, \%guard);

    if ($result->{success}) {
        $c->res->body(encode_json($result));
    } else {
        my $status = $result->{status} ? delete($result->{status})
                   : $result->{error} eq 'Forbidden' ? 403
                   : $result->{error} eq 'Syntax error' ? 422
                   : $result->{error} eq 'No content provided' ? 400
                   : 500;
        $c->res->status($status);
        $c->res->body(encode_json($result));
    }
}


# Log a guarded editor write (todo #2924). Never logs file content.
sub _ai2_log_editor_write {
    my ($self, $c, $action, $rel_path, $result, $guard) = @_;
    return unless ref $result eq 'HASH';
    my $code = $result->{code} // '';
    return if $result->{success} && !($guard && ($guard->{confirm_shrink} || $guard->{ack_insecure_tls}));
    eval {
        $self->logging->log_with_details($c, ($result->{success} ? 'info' : 'warn'), __FILE__, __LINE__,
            'ai2_editor_write',
            sprintf('%s user=%s path=%s result=%s%s%s', $action, ($c->session->{username} || '?'),
                substr(defined $rel_path && !ref $rel_path ? $rel_path : '', 0, 200),
                ($result->{success} ? 'saved' : 'refused'),
                (length $code ? " code=$code" : ''),
                ($guard ? join('', map { $guard->{$_} ? " $_=1" : '' } qw(confirm_shrink ack_insecure_tls)) : '')));
        1;
    };
    return;
}

# POST /ai2/apply_edits  { edits: [ {path, search, replace}, ... ], confirm_shrink?, ack_insecure_tls? }
# Change-only edits (todo #2924, E4b). Developer/admin only (auto() +
# _ai2_require_editor_role). All-or-nothing: every SEARCH must match its file
# exactly once, every file must pass the save_file guards, and nothing is
# written otherwise. See Comserv::Util::EditorEdits. Logged without content.
sub apply_edits :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);

    $c->res->content_type('application/json');

    my $body;
    try {
        my $body_fh = $c->req->body;
        my $json_text = $body_fh ? do { local $/; <$body_fh> } : '';
        $body = decode_json($json_text || '{}');
    } catch {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid JSON' }));
        return;
    };
    unless (ref $body eq 'HASH') {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid JSON' }));
        return;
    }

    my %guard = (confirm_shrink => ($body->{confirm_shrink} ? 1 : 0), ack_insecure_tls => ($body->{ack_insecure_tls} ? 1 : 0));
    require Comserv::Util::EditorEdits;
    my $result = Comserv::Util::EditorEdits->apply($c, $body->{edits}, %guard);

    my $who  = $c->session->{username} || '?';
    my @edit = ref $body->{edits} eq 'ARRAY' ? @{ $body->{edits} } : ();
    my %seen;
    my @paths = grep { !$seen{$_}++ } map { ref $_ eq 'HASH' && defined $_->{path} && !ref $_->{path} ? substr($_->{path}, 0, 200) : () } @edit;
    eval {
        if ($result->{success}) {
            for my $f (@{ $result->{files} || [] }) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ai2_apply_edits',
                    sprintf('apply_edits user=%s path=%s result=saved hunks=%d bytes=%d%s', $who, $f->{path},
                        $f->{hunks}, $f->{bytes}, join('', map { $guard{$_} ? " $_=1" : '' } qw(confirm_shrink ack_insecure_tls))));
            }
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ai2_apply_edits',
                sprintf('apply_edits user=%s paths=%s result=refused code=%s hunks=%d', $who,
                    join(',', @paths[0 .. ($#paths > 4 ? 4 : $#paths)]), ($result->{code} // ''), scalar(@edit)));
        }
        1;
    };

    unless ($result->{success}) {
        $c->res->status(delete($result->{status}) || 500);
    }
    $c->res->body(encode_json($result));
}

# POST /ai2/create_file  { path, content }
# Creates a NEW file under the editor root (todo #2924, E2). Developer/admin
# only (auto() + _ai2_require_editor_role). The path is relative and confined
# by Comserv::Util::EditorFile::create_file; an existing file is never
# overwritten here (409) - use save_file for that.
sub create_file :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_ai2_require_editor_role($c);

    $c->res->content_type('application/json');

    my $body;
    try {
        my $body_fh = $c->req->body;
        my $json_text = $body_fh ? do { local $/; <$body_fh> } : '';
        $body = decode_json($json_text || '{}');
    } catch {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid JSON' }));
        return;
    };
    return unless ref $body eq 'HASH';

    my $rel_path = $body->{path};
    my $content  = $body->{content};
    $rel_path = '' unless defined $rel_path && !ref $rel_path;

    my $ef     = Comserv::Util::EditorFile->new($c);
    my %guard  = (ack_insecure_tls => ($body->{ack_insecure_tls} ? 1 : 0));
    my $result = $ef->create_file($c, $rel_path, $content, %guard);

    my $who = $c->session->{username} || '?';
    eval {
        $self->logging->log_with_details($c, ($result->{success} ? 'info' : 'warn'), __FILE__, __LINE__,
            'ai2_create_file',
            sprintf('create_file user=%s path=%s result=%s%s bytes=%s', $who,
                substr($rel_path, 0, 200),
                ($result->{success} ? 'created' : 'refused'),
                ($result->{success} ? '' : ' (' . ($result->{error} // '') . ')'),
                (defined $content && !ref $content ? length($content) : 0)));
        1;
    };

    if ($result->{success}) {
        $c->res->body(encode_json({ success => 1, created => 1, path => $result->{rel_path},
                                    bytes => $result->{bytes}, mtime => $result->{mtime} }));
    } else {
        my $status = delete($result->{status}) || 500;
        $c->res->status($status);
        $c->res->body(encode_json($result));
    }
}

# -------------------------------------------------------------------
# Git diff for the AI2 editor
#
# Lets the code editor show the working-tree diff (vs HEAD) of the file
# currently open/modified, and a parsed change-set so the file tree can be
# badged (M / U). Reuses Comserv::Util::Git so it inherits the same repo
# resolution and argv whitelisting. Auth: a logged-in admin or developer.
# -------------------------------------------------------------------

sub _ai2_require_editor_role {
    my ($self, $c) = @_;
    # Content "editor" is a site/content role, not code-editor access.
    # Shanta's rule: the AI editor is available only to developer and admin.
    my $allowed = ($c->session->{username}
        && grep { $_ =~ /^(admin|developer)$/i }
               (ref($c->session->{roles}) ? @{$c->session->{roles}}
                : split(/\s*,\s*/, $c->session->{roles} || ''))) ? 1 : 0;
    # AF-12 phase 1 (todo #2982): log-only comparison with Util::RoleCheck. Returns $allowed unchanged.
    require Comserv::Util::RoleCheck;
    Comserv::Util::RoleCheck::shadow($c, 'ai_editor', $allowed, 'AI2::_ai2_require_editor_role');
    return 1 if $allowed;
    $c->res->status(403);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => 0, error => 'Editor access required' }));
    return 0;
}

# Map an app-relative editor path (rooted at the Catalyst app dir) to the
# path git sees (rooted at the repo root, typically one level up). We do this
# by resolving both to absolute paths and stripping the repo-root prefix, so
# it is correct regardless of which subdir the file lives in.
# Map an app-relative editor path (rooted at the Catalyst app dir) to the
# path git sees. CRITICAL: the git repo root is resolved by the SAME
# Util::Git->repo_path() that the git _run uses (config git_repo_path /
# $ENV{COMSERV_GIT_REPO} / path_to('..')). In some deployments the repo root
# IS the app dir (Comserv/), not one level up -- so we must strip that actual
# repo root, never a hardcoded path_to('..'). Absolute paths are also accepted.
# Map an app-relative editor path (rooted at the Catalyst app dir) to the
# path git sees. The diff is run with `git -C $repo` (Util::Git->_run), and
# $repo may point at a subdir of the real repository (e.g. Comserv/ while the
# actual .git lives one level up at comserv2/). git interprets a relative diff
# path against the REPO TOPLEVEL, not against $repo, so we must strip the true
# toplevel prefix -- resolved live via `git rev-parse --show-toplevel` (with a
# repo_path() fallback). Absolute paths are also accepted.
# Map an app-relative editor path (as the frontend sends it) to the path
# git expects. We deliberately do NOT hardcode any app/repo directory: everything
# is derived from the running process and from git itself, so this works under
# any deployment (Zenflow-style workflow, Docker, monorepo, app-dir repo, etc.).
#
#   * The app directory is wherever THIS code runs (Catalyst path_to(''), made
#     absolute via Cwd) -- never a literal string.
#   * git is run from repo_path() (Util::Git->_run already does `git -C <repo>`).
#   * git tells us how to express a path relative to the repo root via
#     `git rev-parse --show-prefix` (e.g. "Comserv/" when the app dir is a
#     subdir of the repo, or "" when the app dir IS the repo). So the
#     toplevel-relative path = show-prefix + app-relative path. No string math
#     on "Comserv"/"comserv2" that could double up.
sub _ai2_repo_rel_path {
    my ($self, $c, $rel_path) = @_;
    require Cwd;
    require File::Spec;
    my $app_dir = Cwd::abs_path($c->path_to('')->stringify) || $c->path_to('')->absolute->stringify;
    $app_dir = File::Spec->canonpath($app_dir);

    my $git = Comserv::Util::Git->new(logging => $self->logging);

    # The directory git actually runs in (Util::Git->_run does `git -C <repo>`).
    my $repo_root = $git->repo_path($c);
    $repo_root = $c->path_to('..')->absolute->stringify unless $repo_root;
    $repo_root = File::Spec->canonpath(Cwd::abs_path($repo_root) || $repo_root);

    # The path git wants is relative to $repo_root. Compute it as the relative
    # path from $repo_root down to the app dir (e.g. "Comserv/"), joined with the
    # app-relative file path. This is deployment-agnostic: it does not depend on
    # git's current working directory or any hardcoded string, so it works for a
    # Zenflow/Docker/monorepo layout as well as an app-dir repo.
    my $prefix = '';
    eval {
        my $rel = File::Spec->abs2rel($app_dir, $repo_root);
        $rel =~ s#\\#/#g;
        if (length $rel && $rel ne '.') {
            $prefix = $rel;
            $prefix .= '/' unless $prefix =~ m#/$#;
        }
    };

    # Normalise the incoming path. The frontend usually sends an app-relative
    # path, but it may also send an absolute path (e.g. the full repo path) or
    # one carrying a "Comserv/" repo-subdir prefix. Strip a leading slash, a
    # leading "Comserv/" prefix, AND any leading absolute prefix that equals the
    # resolved repo root or app dir so the result is always repo-relative. This
    # prevents the doubled-path bug (app_dir + absolute path => ".../Comserv/../home/.../Comserv/...").
    my $p = $rel_path;
    $p =~ s#\\#/#g;
    $p =~ s#^/+##;
    $p =~ s#^Comserv/##;
    for my $base ($app_dir, $repo_root) {
        my $qb = quotemeta($base);
        $p =~ s#^$qb/?##;
    }
    $p =~ s#^/+##;

    my $repo_rel = $prefix . $p;
    $repo_rel =~ s#^/+##;
    return $repo_rel;
}

# GET /ai2/git_status
# Returns parsed working-tree status so the editor can badge changed files.
sub git_status :Local :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);

    my $git = Comserv::Util::Git->new(logging => $self->logging);
    my $st  = $git->get_git_status($c);

    $c->res->body(encode_json({
        success          => 1,
        has_changes      => $st->{has_changes} ? 1 : 0,
        staged_files     => $st->{staged_files}    // [],
        modified_files   => $st->{modified_files}  // [],
        untracked_files  => $st->{untracked_files} // [],
    }));
}

# GET /ai2/file_diff?path=<app-relative editor path>
# Returns the unified diff of that file vs HEAD. For untracked (new) files we
# diff against /dev/null so the full new content shows as additions.
sub file_diff :Local :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);

    my $rel_path = $c->req->param('path') || '';
    unless (length $rel_path) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'path required' }));
        return;
    }

    my $repo_rel = $self->_ai2_repo_rel_path($c, $rel_path);
    unless (defined $repo_rel) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid path' }));
        return;
    }

    my $git  = Comserv::Util::Git->new(logging => $self->logging);

    # Resolve the REAL on-disk location of the file WITHOUT any hardcoded path.
    # The frontend sends an app-relative editor path (it may already include a
    # "Comserv/" prefix or the repo root, and may even be absolute). Blindly
    # catfile()'ing it onto $app_dir double-appends the repo/app dir and produces
    # a bogus path like "Comserv/../home/.../Comserv/Comserv/..." (observed in the
    # error audit). Instead derive the on-disk path from the SAME repo_rel that
    # git itself uses (computed above via _ai2_repo_rel_path) joined to the
    # resolved git repo root, then confine it to that root to block traversal.
    my $repo_root = $git->repo_path($c);
    $repo_root = $c->path_to('..')->absolute->stringify unless $repo_root;
    $repo_root = File::Spec->canonpath(Cwd::abs_path($repo_root) || $repo_root);
    my $abs = File::Spec->canonpath(File::Spec->catfile($repo_root, $repo_rel));
    my $repo_re = quotemeta($repo_root);
    unless ($abs =~ /^$repo_re/) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid path' }));
        return;
    }

    # "New" means git does not track it (untracked) — not merely "not found
    # under the configured repo path". Use ls-files so the tracked-vs-new
    # decision matches what git diff will actually show.
    my $tracked = $git->_run($c, 'ls-files', '--error-unmatch', '--', $repo_rel);
    my $is_new = ($tracked && $tracked->{success}) ? 0 : 1;

    # git diff exits 1 when there ARE differences (expected, not an error), so
    # we treat "exit != 0 but produced output" as success. For untracked (new)
    # files diff against /dev/null so the full new content shows as additions.
    my $r = $is_new
        ? $git->_run($c, 'diff', '--no-index', '/dev/null', $abs)
        : $git->_run($c, 'diff', 'HEAD', '--', $repo_rel);

    if (!$r->{success} && !length($r->{output} // '')) {
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => $r->{error} || 'diff failed' }));
        return;
    }

    $c->res->body(encode_json({
        success  => 1,
        path     => $rel_path,
        is_new   => $is_new ? 1 : 0,
        diff     => $r->{output} // '',
    }));
}

# GET /ai2/file_tree
# Returns the full project file tree (rooted at the app dir, $c->path_to(''))
# as a nested structure so the editor Project panel can render every file,
# with changed files surfaced at the top by the frontend (via /ai2/git_status).
# Admin or developer role, same guard as the rest of AI2. No shell, no
# chdir — pure readdir recursion, path-confined to the project root.
sub file_tree :Local :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);

    my $root = $c->path_to('')->absolute->stringify;

    # Directories that are never part of the editable source tree.
    my %SKIP_DIR = map { $_ => 1 } qw(
        .git node_modules blib .hermes logs tmp
        static/vendor static/js/vendor vendor
    );

    my @tree;

    my $walk;
    $walk = sub {
        my ($abs_dir, $rel_dir, $into) = @_;
        opendir(my $dh, $abs_dir) or return;
        my @entries = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
        closedir($dh);

        my (@dirs, @files);
        for my $name (sort @entries) {
            my $abs = File::Spec->catfile($abs_dir, $name);
            my $rel = length($rel_dir) ? "$rel_dir/$name" : $name;
            if (-d $abs) {
                next if $SKIP_DIR{$name} || $SKIP_DIR{$rel};
                push @dirs, { type => 'dir', name => $name, path => $rel, children => [] };
            } elsif (-f $abs) {
                # Skip backup files, swap, and editor temp artifacts.
                next if $name =~ /\.(bak|swp|tmp)$/;
                push @files, { type => 'file', name => $name, path => $rel };
            }
        }
        # Dirs first (so the tree reads like a real explorer), then files.
        for my $d (@dirs) {
            my $child_abs = File::Spec->catfile($abs_dir, $d->{name});
            $walk->($child_abs, $d->{path}, $d->{children});
            push @$into, $d;
        }
        push @$into, @files;
    };

    $walk->($root, '', \@tree);

    $c->res->body(encode_json({
        success => 1,
        root    => $root,
        tree    => \@tree,
    }));
}


# GET /ai2/handoffs — list ~/.comserv/handoffs/*.md for editor/developer/admin.
# Read-only. Sorted latest first. Missing folder returns an empty list.
sub handoffs :Local :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);
    unless (uc($c->req->method // '') eq 'GET' || uc($c->req->method // '') eq 'HEAD') {
        $c->res->header('Allow' => 'GET, HEAD');
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'GET only' }));
        return;
    }
    my $util = Comserv::Util::Handoffs->new;
    my $items = eval { $util->list } || [];
    my @out;
    for my $it (@$items) {
        push @out, {
            name  => $it->{name},
            path  => $it->{path},
            title => $it->{title},
            size  => $it->{size},
            mtime => $it->{mtime},
        };
    }
    $c->res->body(encode_json({ success => 1, handoffs => \@out }));
}

# GET /ai2/handoffs/open?name=YYYY-MM-DD-todo-N-slug.md
# Read-only open. Path is confined to the handoffs folder (realpath).
sub handoffs_open :Path('handoffs/open') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);
    unless (uc($c->req->method // '') eq 'GET' || uc($c->req->method // '') eq 'HEAD') {
        $c->res->header('Allow' => 'GET, HEAD');
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'GET only' }));
        return;
    }
    my $name = $c->req->param('name') // '';
    my $util = Comserv::Util::Handoffs->new;
    my ($data, $err) = $util->read_file($name);
    if ($err) {
        my $status = $err eq 'invalid' ? 400
                   : $err eq 'not_found' ? 404
                   : $err eq 'too_large' ? 413
                   : $err eq 'unavailable' ? 404
                   : 403;
        $c->res->status($status);
        $c->res->body(encode_json({ success => 0, error => $err }));
        return;
    }
    $c->res->body(encode_json({
        success => 1,
        name    => $data->{name},
        path    => $data->{path},
        title   => $data->{title},
        content => $data->{content},
        readonly => 1,
    }));
}

# -------------------------------------------------------------------
# Diagnostic / test surface for the v2 AI system.
#
# These exist so the system can be inspected and exercised WITHOUT a browser
# login — the AI tester logs in via /ai2/token-login (acting as the real
# user) and then calls /ai2/diagnostics and /ai2/test_model to see
# exactly what the user would see. No app restart required (Starman -r
# reloads .pm on save).
# -------------------------------------------------------------------

# Resolve the path to the application event log (Util::Logging writes here).
sub _app_log_file {
    my ($self, $c) = @_;
    my $dir = $ENV{'COMSERV_LOG_DIR'}
        || File::Spec->catdir($c->path_to('')->stringify, 'logs');
    return File::Spec->catfile($dir, 'application.log');
}

# GET /ai2/diagnostics — live "what is the system doing" snapshot.
# Auth: any logged-in user may read their own view; admins see key state.
# Localhost/LAN bypass (no session) matches Api.pm system_logs/hardware_metrics.
sub diagnostics :Local :Args(0) {
    my ($self, $c) = @_;

    $c->res->content_type('application/json');

    # Localhost / 192.168.1.0/24 LAN bypass (same trusted-address pattern as
    # Api.pm system_logs / hardware_metrics). Remote still needs a session.
    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);

    unless ($is_local || $c->session->{username}) {
        $c->res->status(401);
        $c->res->body(encode_json({ success => 0, error => 'Authentication required' }));
        return;
    }

    my $is_admin = grep { $_ =~ /^(admin|developer|editor)$/i }
        (ref($c->session->{roles}) ? @{$c->session->{roles}}
         : split(/\s*,\s*/, $c->session->{roles} || ''));

    my %diag;

    # --- Ollama: live model tags from the configured host ---
    try {
        my $ollama = $c->model('AI2::Provider::Ollama');
        my ($host, $port) = $ollama->resolve_host($c);
        my $ua   = LWP::UserAgent->new(timeout => 5);
        my $res  = $ua->get("http://$host:$port/api/tags");
        if ($res && $res->is_success) {
            my $d = eval { decode_json($res->decoded_content) };
            $diag{ollama} = {
                host        => $host,
                port        => $port,
                reachable   => 1,
                model_count => $d && $d->{models} ? scalar(@{$d->{models}}) : 0,
                models      => [ map { $_->{name} } @{$d->{models} || []} ],
            };
        } else {
            $diag{ollama} = { host => $host, port => $port, reachable => 0 };
        }
    } catch {
        $diag{ollama} = { error => "probe failed: $_" };
    };

    # --- Provider key state (admin only — never expose keys) ---
    if ($is_admin) {
        my %keys;
        for my $svc (qw(grok openrouter)) {
            my $cls = $svc eq 'grok' ? 'AI2::Provider::Grok'
                                         : 'AI2::Provider::OpenRouter';
            my $prov = try { $c->model($cls) } catch { undef };
            my $has  = try { $prov && $prov->can('_resolve_api_key')
                                  && $prov->_resolve_api_key($c) } catch { undef };
            $keys{$svc} = $has ? 1 : 0;
        }
        $diag{provider_keys} = \%keys;
    }

    # --- Router context preferences (what the brain prefers per role) ---
    try {
        my $router = $c->model('AI2::Router');
        $diag{router} = {
            context_prefs => $router->context_prefs,
            hardcoded_fallback => 'phi4:14b',
        };
    } catch {
        $diag{router} = { error => "unavailable: $_" };
    };

    # --- v2 catalog the widget would actually show (as this user) ---
    try {
        $diag{catalog} = $c->model('AI2')->get_available_models($c);
        my $router = $c->model('AI2::Router');
        $diag{failover} = $router->failover_snapshot($c) if $router && $router->can('failover_snapshot');
    } catch {
        $diag{catalog} = { error => "unavailable: $_" };
    };

    # --- Recent application.log lines (tail) ---
    try {
        my $log = $self->_app_log_file($c);
        my @lines;
        if (-f $log) {
            open my $fh, '<', $log or die "open $log: $!";
            my @all = <$fh>;
            close $fh;
            my @tail = @all > 40 ? @all[-40 .. $#all] : @all;
            @lines = map { s/^\s+|\s+$//gr } @tail;
        }
        $diag{recent_log} = \@lines;
    } catch {
        $diag{recent_log} = [ "log read failed: $_" ];
    };

    $diag{auth} = {
        username  => $c->session->{username},
        is_admin  => $is_admin ? 1 : 0,
        roles     => $c->session->{roles},
    };

    # --- Persist the snapshot so it can be reviewed later (the
    # "translation" of live system state, not lost in a terminal). ---
    try {
        my $dir = File::Spec->catdir($c->path_to('')->stringify, 'logs', 'ai2_diagnostics');
        make_path($dir) unless -d $dir;
        my $stamp = DateTime->now->ymd . '-' . do { my @t = localtime; sprintf '%02d%02d%02d', $t[2], $t[1], $t[0] };
        my $who = $c->session->{username} || 'guest';
        $who =~ s/[^A-Za-z0-9_.-]/_/g;
        my $out = File::Spec->catfile($dir, "$stamp-$who.json");
        if (open my $ofh, '>', $out) {
            print $ofh encode_json({ %diag });
            close $ofh;
            $diag{saved_snapshot} = "logs/ai2_diagnostics/" . "$stamp-$who.json";
        }
    } catch {
        $diag{saved_snapshot} = "save failed: $_";
    };

    $c->res->body(encode_json({ success => 1, diagnostics => \%diag }));
}

# GET /ai2/test_model?provider=ollama&model=phi4:14b — self-test a
# provider/model the way the user would, returning the raw model reply.
# Auth: any logged-in user (admin for external providers).
sub test_model :Local :Args(0) {
    my ($self, $c) = @_;

    $c->res->content_type('application/json');

    unless ($c->session->{username}) {
        $c->res->status(401);
        $c->res->body(encode_json({ success => 0, error => 'Authentication required' }));
        return;
    }

    my $provider = $c->req->param('provider') || 'ollama';
    my $model    = $c->req->param('model')    || '';
    unless ($model) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'model parameter required' }));
        return;
    }

    # External providers require admin key resolution.
    my $is_admin = grep { $_ =~ /^(admin|developer|editor)$/i }
        (ref($c->session->{roles}) ? @{$c->session->{roles}}
         : split(/\s*,\s*/, $c->session->{roles} || ''));
    if ($provider ne 'ollama' && !$is_admin) {
        $c->res->status(403);
        $c->res->body(encode_json({ success => 0, error => 'Admin role required for external provider test' }));
        return;
    }

    my $result = try {
        my $dispatch = {
            ollama     => 'AI2::Provider::Ollama',
            grok       => 'AI2::Provider::Grok',
            openrouter => 'AI2::Provider::OpenRouter',
            external   => 'AI2::Provider::OpenRouter',
        };
        my $cls = $dispatch->{$provider} || 'AI2::Provider::Ollama';
        my $prov = $c->model($cls);
        unless ($prov && $prov->can('chat')) {
            die "No chat client for provider $provider";
        }
        my ($host, $port) = $prov->can('resolve_host')
            ? $prov->resolve_host($c)
            : ($c->config->{Ollama}{host} || '192.168.1.199',
               $c->config->{Ollama}{port} || 11434);
        $prov->chat($c,
            messages => [{ role => 'user',
                content => "Reply with exactly the word PONG to confirm you are working." }],
            model    => $model,
            host     => $host,
            port     => $port,
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_test_model', "test failed: $_");
        { success => 0, error => "Test threw: $_" };
    };

    $result //= { success => 0, error => 'No response' };
    $c->res->body(encode_json({
        success  => $result->{success} ? 1 : 0,
        provider => $provider,
        model    => $result->{model} || $model,
        response => $result->{response} // '',
        error    => $result->{error},
    }));
}

# POST /ai2/token-login — agent/test harness login.
#
# Mirrors the existing /api/* Bearer-token model: an admin generates a
# token (here, via the same ApiToken table), and this endpoint exchanges a
# token for a real authenticated Catalyst session — so a CLI/agent can act
# as the user and see exactly what the user would see (the v2 catalog,
# chat, diagnostics). Local + token only; never a browser login.
sub token_login :Local :Args(0) {
    my ($self, $c) = @_;

    $c->res->content_type('application/json');

    unless ($c->request->method eq 'POST') {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'Method not allowed' }));
        return;
    }

    my $body = {};
    try {
        if ($c->req->can('data') && ref($c->req->data) eq 'HASH') {
            $body = $c->req->data;
        } elsif (my $raw = $c->req->body) {
            $body = decode_json($raw) if length($raw);
        }
    } catch { };
    $body = {} unless ref($body) eq 'HASH';

    # Accept the token from JSON body, form params, OR query string so the
    # endpoint is testable without fighting Catalyst's POST-body buffering.
    my $token = $body->{token}
             || $c->req->param('token')
             || $c->req->query_params->{token}
             || '';
    unless ($token) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'token required' }));
        return;
    }

    my $validation = Comserv::Util::ApiTokenValidator->validate_token($c, $token);
    unless ($validation->{valid}) {
        $c->res->status(401);
        $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Invalid token' }));
        return;
    }

    my $schema = try { $c->model('DBEncy')->schema } catch { undef };
    my $user   = $schema && $schema->resultset('User')->find($validation->{user_id});
    unless ($user) {
        $c->res->status(401);
        $c->res->body(encode_json({ success => 0, error => 'Token user not found' }));
        return;
    }

    # Establish the real Catalyst session exactly as User.pm login does.
    $c->session->{user_id}  = $user->id;
    $c->session->{username} = $user->username;
    $c->session->{roles}    = $user->roles || 'user';
    $c->session->{SiteName} = $user->sitename if $user->can('sitename') && $user->sitename;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'ai2_token_login', "Agent session established for user " . $user->username);

    $c->res->body(encode_json({
        success  => 1,
        user_id  => $user->id,
        username => $user->username,
        roles    => $user->roles,
        message  => 'Session established. Subsequent /ai2/* calls act as this user.',
    }));
}

# Todo #2744: every /ai2/chat early return (PhotoIntent, HelpDesk, Todo, Page,
# Invoice, Scheduler, CodeRead, GitFix, FocusTune) must persist both the user
# prompt and the returned reply to ai_messages via Chat::persist_exchange, and
# return the saved conversation_id / title / created_at to the client.
sub _persist_early_chat {
    my ($self, $c, $payload, %ctx) = @_;
    return $payload unless ref($payload) eq 'HASH';
    # Picks and bare errors have no response text. Put it on a copy so the
    # client payload stays as the caller built it. The save itself is
    # Chat::_persist_early_return, the same method process() uses.
    my $for_save = { %$payload };
    if (!defined $for_save->{response} || !length $for_save->{response}) {
        if (ref($for_save->{picks}) eq 'ARRAY') {
            $for_save->{response} = eval { encode_json({ picks => $for_save->{picks}, note => $for_save->{note} }) } || '';
        } elsif (defined $for_save->{error} && length $for_save->{error}) {
            $for_save->{response} = "[Error] $for_save->{error}";
        }
    }
    my $chat = eval { $c->model('AI2::Chat') };
    if (!$chat || !ref $chat) {
        my $err;
        eval {
            require Comserv::Model::AI2::Chat;
            $chat = Comserv::Model::AI2::Chat->new(logging => $self->logging);
            1;
        } or do { $err = $@ || 'Chat->new failed'; };
        if (!$chat || !ref $chat) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'ai2_chat',
                'early chat not saved: AI2::Chat unavailable: ' . ($err || 'no model'));
            return $payload;
        }
    }
    return $payload unless $chat->can('_persist_early_return');
    my $saved = $chat->_persist_early_return($c, {
        prompt             => $ctx{prompt} // '',
        conversation_id    => $payload->{conversation_id} // $ctx{conversation_id},
        agent_id           => $payload->{agent_id} // $ctx{agent_id} // 'general',
        model              => $payload->{model} // $ctx{model} // '',
        phase              => $ctx{phase},
        page_path          => $ctx{page_path},
        project_id         => $ctx{project_id},
        task_id            => $ctx{task_id},
        audio_file_id      => $ctx{audio_file_id},
        transcript_file_id => $ctx{transcript_file_id},
    }, $for_save);
    if ($saved && ref($saved) eq 'HASH') {
        $payload->{conversation_id} = $saved->{conversation_id} if $saved->{conversation_id};
        $payload->{title}           = $saved->{title}           if defined $saved->{title} && !defined $payload->{title};
        $payload->{created_at}      = $saved->{created_at}      if $saved->{created_at} && !$payload->{created_at};
    }
    return $payload;
}

# -------------------------------------------------------------------
# Main chat endpoint (v2). Mirrors the v1 /ai/chat request/response
# contract so local-chat.js needs no other changes - just point
# config.apiEndpoints.generateResponse at /ai2/chat. Routing of
# provider+model is delegated to Model::AI2::Router (openrouter/grok/
# ollama all handled), so any model in the dropdown works.
# -------------------------------------------------------------------
sub chat :Local :Args(0) {
    my ($self, $c) = @_;

    # 2026-10-31: public hosts allowed again; Guest requests are limited by
    # Util::AI::GuestGuard below (free models only, per-IP rate, scrubbed fields).

    $c->response->content_type('application/json');

    my $username = $c->session->{username} || 'Guest';
    my $user_id  = $c->session->{user_id};

    # 2026-10-24 (#2605): public-site Guests (no session user_id) may chat on
    # the shared workstation OpenRouter key, FREE models only, per-IP limited
    # (Provider::OpenRouter enforces both). The stash flag is the only way the
    # provider opens that path; it is never set for a logged-in session.
    my $is_guest_chat = (defined $user_id && length $user_id) ? 0 : 1;
    $c->stash->{ai_guest_chat} = 1 if $is_guest_chat;
    my %guest_page;     # AF-10: server-checked page fields for a guest turn

    # Parse JSON body (mirrors v1 parsing)
    my $json_data = {};
    my $content_type = $c->request->content_type || '';
    if ($content_type =~ /application\/json/i) {
        try {
            my $raw = $c->req->can('content') ? $c->req->content : $c->request->body;
            $raw = do { local $/; <$raw> } if ref($raw);
            $json_data = decode_json($raw) if $raw && length($raw);
        } catch {
            $c->res->body(encode_json({ success => 0, error => 'Invalid JSON' }));
            return;
        };
    }
    $json_data //= {};

    if ($is_guest_chat) {
        # Guests: only prompt + sanitised history survive. model, provider,
        # system, user_id, site, role(s), agent, tools and page links are
        # dropped; the free-only rule and guest flag are server-side state.
        require Comserv::Util::AI::GuestGuard;
        my ($clean, $why) = Comserv::Util::AI::GuestGuard->scrub_request($json_data);
        my $gip = Comserv::Util::AI::GuestGuard->client_ip($c);
        if ($why) {
            Comserv::Util::AI::GuestGuard->log_block($c, $gip, $why, $clean->{prompt});
            # AF-10: typing an admin route gets the same neutral answer as a page
            # that does not exist, not a refusal that hints something is there.
            if ($why eq 'admin_route' || $why eq 'traversal' || $why =~ /^param_/) {
                $self->_neutral_chat_reply($c);
                return;
            }
            $c->res->body(encode_json({ success => 0, error => Comserv::Util::AI::GuestGuard->refusal() }));
            return;
        }
        # Page the guest is looking at: only what the server can verify is a page
        # a guest may see is kept. Built into a data block further down; the
        # client `system` text is still dropped.
        require Comserv::Util::AI::PageAccess;
        %guest_page = (
            page_path    => scalar Comserv::Util::AI::PageAccess->normalize_path($json_data->{page_path}),
            page_title   => $json_data->{page_title},
            page_content => $json_data->{page_content},
        );
        $json_data = { prompt => $clean->{prompt}, history => $clean->{history}, agent_id => 'general' };
        if (length $guest_page{page_path}
            && Comserv::Util::AI::PageAccess->path_allowed('guest', $guest_page{page_path})) {
            $json_data->{page_path} = $guest_page{page_path};
        } else {
            %guest_page = ();
        }
    }

    my $prompt  = $json_data->{prompt} // '';
    my $model   = $json_data->{model}  // '';
    my $history = $json_data->{history} // [];
    my $agent_id= $json_data->{agent_id} // '';
    my $agent_id_requested = $agent_id;
    my $editor_phase = lc($json_data->{phase} // '');

    # For editor agents, treat old cheap free defaults as "auto" so Router
    # classification + Supergrok (when available per guard) can run instead of
    # forcing the weak model for initial analyze/evaluation.
    # One definition of "editor agent" (ModelPick::is_editor_agent) so gitfix-*
    # and the rest cannot drift apart (todo #2564).
    require Comserv::Model::AI2::ModelPick;
    if (Comserv::Model::AI2::ModelPick->is_editor_agent($agent_id)) {
        if ($model =~ /cohere\/north-mini|gemma-4-31b-it:free|nemotron-3\.5-lightning:free|north-mini-code:free/i || $model eq '') {
            $model = '';
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ai2_chat',
                "editor agent=$agent_id phase=$editor_phase: treating cheap/empty model as auto for smart router selection");
        }
    }
    unless (Comserv::Util::ModelCatalog->agent_allowed($c, $agent_id)) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            'ai2_chat', "Clamped disallowed agent_id='$agent_id' to general");
        $agent_id = 'general';
        $json_data->{agent_id} = 'general';
    }

    # Remember the request's agent+phase for the whole turn (todo #2564). Every
    # later select_model hop — dispatch_chat, GitFix, focus-tune — inherits it,
    # so the coding chain sees agent=programming instead of agent=(none).
    eval {
        $c->stash->{ai2_agent_ctx} = {
            agent_id => $agent_id_requested || $agent_id,
            phase    => $editor_phase,
            surface  => ($editor_phase || Comserv::Model::AI2::ModelPick->is_editor_agent($agent_id)) ? 'editor' : 'chat',
        };
    };
    my $system  = $json_data->{system} // '';
    my $page_path   = $json_data->{page_path} // '';
    my $page_title  = $json_data->{page_title} // '';
    my $page_content= $json_data->{page_content} // '';
    my $page_links  = $json_data->{page_links} // [];
    my $use_search  = $json_data->{use_search} ? 1 : 0;
    my $conversation_id = $json_data->{conversation_id};
    my $project_id = $json_data->{project_id};
    my $task_id    = $json_data->{task_id};
    # Voice recording linkage: when the prompt is a voice transcript, the widget
    # sends the File-table ids from /ai2/transcribe so the saved conversation
    # message can be attached to its audio + transcript files.
    my $audio_file_id      = $json_data->{audio_file_id};
    my $transcript_file_id = $json_data->{transcript_file_id};
    my $skip_role_prompt   = $json_data->{skip_role_prompt} ? 1 : 0;
    my $editor_skip_writes_early = sub {
        require Comserv::Model::AI2::ChatIntent;
        return (Comserv::Model::AI2::ChatIntent::is_editor_agent($agent_id)
            || Comserv::Model::AI2::ChatIntent::is_editor_agent($agent_id_requested)
            || ($editor_phase =~ /^(?:clarify|analyze|plan|verify|implement)$/)) ? 1 : 0;
    };

    # The dropdown sends "provider|model" (e.g. openrouter|anthropic/...,
    # grok|grok-4..., ollama|llama3...). Extract the real model name.
    if ($model && $model =~ /^\s*([^|]+)\|(.+?)\s*$/) {
        $model = $2;
    }

    # Image in chat (signed-in only; GuestGuard already dropped image_data for guests).
    my $image_data = (!$is_guest_chat && defined $json_data->{image_data} && !ref $json_data->{image_data}
                      && length $json_data->{image_data}) ? $json_data->{image_data} : undef;
    my $image_mime = $json_data->{image_mime};
    $prompt = 'What is in this image?' if $image_data && !(defined $prompt && $prompt =~ /\S/);

    unless ($prompt && length($prompt) > 0) {
        $c->res->body(encode_json({ success => 0, error => 'Prompt is required' }));
        return;
    }

    # Shared context for _persist_early_chat() on every early return below (#2744).
    my %early_persist_ctx = (
        prompt             => $prompt,
        conversation_id    => $conversation_id,
        agent_id           => $agent_id,
        model              => $model,
        phase              => $editor_phase,
        page_path          => $page_path,
        project_id         => $project_id,
        task_id            => $task_id,
        audio_file_id      => $audio_file_id,
        transcript_file_id => $transcript_file_id,
    );

    # AF-10 (Shanta Dec 4): the server decides what a requester may be told about
    # pages. A guest or member asking to open, link or list an admin / developer /
    # git / AI-editor page gets the neutral "not found" answer: no model call, no
    # URL, no name, no "you need admin".
    require Comserv::Util::AI::PageAccess;
    my $access_tier = Comserv::Util::AI::PageAccess->tier($c);
    if (Comserv::Util::AI::PageAccess->restricted_probe($access_tier, $prompt)) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ai2_chat',
            "restricted page probe answered neutrally (tier=$access_tier)");
        $self->_neutral_chat_reply($c);
        return;
    }

    my $guest_page_context = '';
    if ($is_guest_chat && length($guest_page{page_path} // '')) {
        my $doc = '';
        if ($guest_page{page_path} ne '/' && Comserv::Controller::AI->can('_page_doc_lookup')) {
            my ($rel, $raw) = eval { Comserv::Controller::AI::_page_doc_lookup($c, $guest_page{page_path}) };
            $doc = Comserv::Controller::AI::_page_doc_clean($raw) if $rel && defined $raw;
        }
        $guest_page_context = Comserv::Util::AI::PageAccess->page_context_block('guest', %guest_page, doc => $doc);
    }

    # ── Inventory photo / barcode intent: the SAME PhotoRead subs as
    # /api/app/photo/* (Android app + web). Chat only draws the card.
    my $photo_hit = (!$is_guest_chat && !$skip_role_prompt && !$editor_skip_writes_early->()) && eval {
        require Comserv::Model::AI2::PhotoIntent;
        Comserv::Model::AI2::PhotoIntent->new->try_chat($c,
            prompt => $prompt, image_data => $image_data, image_mime => $image_mime);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "PhotoIntent try_chat threw: $@");
    }
    if ($photo_hit && $photo_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success         => $photo_hit->{success} ? 1 : 0,
            response        => $photo_hit->{response} // '',
            model           => '(photo-read)',
            provider        => 'ai2-photo',
            needs_web_search=> 0,
            photo_action    => $photo_hit->{photo_action},
            conversation_id => $conversation_id,
            thinking        => [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # ── Create-HelpDesk-ticket intent BEFORE todo / LLM.
    # Ticket prompts that mention "todo" (bug subjects) must not fall into
    # TodoCreate's project picker (3D-20260907-3180 / 6510). Use ->new: a newly
    # added Model::* is not in Catalyst's registry until process start.
    # AI Editor never writes tickets/todos from the loaded buffer (#2423).
    require Comserv::Model::AI2::ChatIntent;
    my $editor_skip_writes = Comserv::Model::AI2::ChatIntent::is_editor_agent($agent_id)
        || Comserv::Model::AI2::ChatIntent::is_editor_agent($agent_id_requested)
        || ($editor_phase =~ /^(?:clarify|analyze|plan|verify|implement)$/);
    # Guests may create HelpDesk tickets (public-form parity) through the
    # shared SpamGuard honeypot + rate limit; the brain asks for an email.
    # Todo intercepts below stay logged-in-only.
    my $hd_hit = (!$skip_role_prompt && !$editor_skip_writes) && eval {
        require Comserv::Model::AI2::HelpDeskTicketCreate;
        my $hbrain = eval { $c->model('AI2::HelpDeskTicketCreate') };
        $hbrain = Comserv::Model::AI2::HelpDeskTicketCreate->new if !$hbrain || !ref $hbrain;
        $hbrain->try_chat_create($c,
            prompt    => $prompt,
            page_path => $page_path,
        );
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "HelpDeskTicketCreate try_chat_create threw: $@");
    }
    if ($hd_hit && $hd_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success         => $hd_hit->{success} ? 1 : 0,
            response        => $hd_hit->{response} // '',
            model           => $hd_hit->{model} // '(helpdesk-ticket-create)',
            provider        => $hd_hit->{provider} // 'ai2-helpdesk',
            needs_web_search=> 0,
            error           => $hd_hit->{error},
            ticket_action   => $hd_hit->{ticket_action},
            conversation_id => $conversation_id,
            thinking        => [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # ── Create-todo intent: AFTER ticket, BEFORE the LLM. Free/small models
    # invent a fake "Add" box instead of emitting [ACTION: create_todo].
    # AI Editor: never intercept, even if the buffer says "create a todo" (#2423).
    my $todo_hit;
    if (!$is_guest_chat && !$skip_role_prompt && !$editor_skip_writes) {
        $todo_hit = eval {
            require Comserv::Model::AI2::TodoCreate;
            my $brain = eval { $c->model('AI2::TodoCreate') };
            $brain = Comserv::Model::AI2::TodoCreate->new if !$brain || !ref $brain;
            $brain->try_chat_create($c,
                prompt    => $prompt,
                page_path => $page_path,
            );
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'ai2_chat', "TodoCreate try_chat_create threw: $@");
        }
        if ($todo_hit && $todo_hit->{handled}) {
            my $payload = $self->_persist_early_chat($c, {
                success         => $todo_hit->{success} ? 1 : 0,
                response        => $todo_hit->{response} // '',
                model           => $todo_hit->{model} // '(todo-create)',
                provider        => $todo_hit->{provider} // 'ai2-todo',
                needs_web_search=> 0,
                error           => $todo_hit->{error},
                todo_action     => $todo_hit->{todo_action},
                conversation_id => $conversation_id,
                thinking        => [],
            }, %early_persist_ctx);
            $c->res->body(encode_json($payload));
            return;
        }
    }

    # Page-create intent (Nov 5 2026): admins only; saves a NEW draft page
    # through Controller::Pages::create_page_record. Never publishes.
    my $page_hit = (!$is_guest_chat && !$skip_role_prompt && !$editor_skip_writes) && eval {
        require Comserv::Model::AI2::PageCreate;
        Comserv::Model::AI2::PageCreate->new->try_chat_create($c, prompt => $prompt);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "PageCreate try_chat_create threw: $@");
    }
    if ($page_hit && $page_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success         => $page_hit->{success} ? 1 : 0,
            response        => $page_hit->{response} // '',
            model           => $page_hit->{model} // '(page-create)',
            provider        => $page_hit->{provider} // 'ai2-page',
            needs_web_search=> 0,
            page_action     => $page_hit->{page_action},
            conversation_id => $conversation_id,
            thinking        => [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # Invoice-create intent: BEFORE the LLM. Draft only; never posts GL.
    my $inv_hit = (!$is_guest_chat && !$skip_role_prompt && !$editor_skip_writes) && eval {
        require Comserv::Model::AI2::InvoiceCreate;
        my $ibrain = eval { $c->model('AI2::InvoiceCreate') };
        $ibrain = Comserv::Model::AI2::InvoiceCreate->new if !$ibrain || !ref $ibrain;
        $ibrain->try_chat_create($c, prompt => $prompt);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "InvoiceCreate try_chat_create threw: $@");
    }
    if ($inv_hit && $inv_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success         => $inv_hit->{success} ? 1 : 0,
            response        => $inv_hit->{response} // '',
            model           => $inv_hit->{model} // '(invoice-create)',
            provider        => $inv_hit->{provider} // 'ai2-invoice',
            needs_web_search=> 0,
            error           => $inv_hit->{error},
            invoice_action  => $inv_hit->{invoice_action},
            conversation_id => $conversation_id,
            thinking        => [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # Scheduler: AFTER todo-create, BEFORE the LLM. Preview by default; WRITE
    # only on apply. Never bulk-reschedules (#2218).
    my $sched_hit = (!$is_guest_chat && !$skip_role_prompt && !$editor_skip_writes) && eval {
        require Comserv::Model::AI2::Scheduler;
        my $sbrain = eval { $c->model('AI2::Scheduler') };
        $sbrain = Comserv::Model::AI2::Scheduler->new if !$sbrain || !ref $sbrain;
        $sbrain->try_chat_schedule($c, prompt => $prompt);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "Scheduler try_chat_schedule threw: $@");
    }
    if ($sched_hit && $sched_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success          => $sched_hit->{success} ? 1 : 0,
            response         => $sched_hit->{response} // '',
            model            => $sched_hit->{model} // '(scheduler)',
            provider         => $sched_hit->{provider} // 'ai2-scheduler',
            needs_web_search => 0,
            error            => $sched_hit->{error},
            schedule_action  => $sched_hit->{schedule_action},
            conversation_id  => $conversation_id,
            thinking         => [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # Code-read: "can you read the files" must not reach Hy3.
    if (!$is_guest_chat && (lc($agent_id) =~ /^(?:code|coding|programming)$/ || ($prompt =~ /\b(read|files|source|codebase|filesystem)\b/i))) {
        my $read_hit = eval {
            require Comserv::Model::AI2::CodeRead;
            my $brain = eval { $c->model('AI2::CodeRead') };
            $brain = Comserv::Model::AI2::CodeRead->new if !$brain || !ref $brain;
            $brain->try_chat_read($c,
                prompt       => $prompt,
                page_path    => $page_path,
                page_content => $page_content,
            );
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'ai2_chat', "CodeRead try_chat_read threw: $@");
        }
        if ($read_hit && $read_hit->{handled}) {
            my $payload = $self->_persist_early_chat($c, {
                success          => $read_hit->{success} ? 1 : 0,
                response         => $read_hit->{response} // '',
                model            => $read_hit->{model} // '(code-read)',
                provider         => $read_hit->{provider} // 'ai2-coderead',
                needs_web_search => 0,
                files_read       => $read_hit->{files_read} || [],
                conversation_id  => $conversation_id,
                thinking         => [],
            }, %early_persist_ctx);
            $c->res->body(encode_json($payload));
            return;
        }
    }

    # Git path rejection fixer — Router chooses models per sub-step + decision models.
    # Triggered from AI editor when user pastes "Rejected unsafe or unknown path(s)" error.
    # Admin tool: Guests never reach GitFix (router-analysed git/admin diagnosis).
    my $gitfix_hit = $is_guest_chat ? undef : eval {
        require Comserv::Model::AI2::GitFix;
        my $brain = eval { $c->model('AI2::GitFix') } || Comserv::Model::AI2::GitFix->new;
        $brain->try_chat_fix($c, prompt => $prompt);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'ai2_chat', "GitFix threw: $@");
    }
    if ($gitfix_hit && $gitfix_hit->{handled}) {
        my $payload = $self->_persist_early_chat($c, {
            success => $gitfix_hit->{success} ? 1 : 0,
            response => $gitfix_hit->{response} // '',
            model => $gitfix_hit->{model} // '(router-gitfix)',
            provider => $gitfix_hit->{provider} // 'ai2-gitfix',
            git_fix_proposal => $gitfix_hit->{git_fix_proposal} || 0,
            verification_steps => $gitfix_hit->{verification_steps} || [],
            conversation_id => $conversation_id,
            thinking => $gitfix_hit->{thinking} || [],
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # ── Focus-Tune agent: "what are my top 5 todos by function?" ──
    # Delegates to Model::AI2::FocusTune (the SAME brain the /api/focus/top5
    # UI button uses) so the question is answerable from Chat-with-AI too.
    # Triggered by the 'focustune' agent_id OR a natural-language intent.
    # Programming/coding agents in AI Editor must not divert to FocusTune on plan/build words.
    # AF-11: the Page & newsletter helper (editor role) is not a Focus-Tune agent either.
    my $editor_prog = (Comserv::Model::AI2::ModelPick->is_editor_agent($agent_id) || lc($agent_id) eq 'page_newsletter_helper') ? 1 : 0;
    # Admin tool: FocusTune reads the todo queue; Guests never get it.
    my $is_focus = (!$is_guest_chat) && (!$editor_prog) && ((lc($agent_id) eq 'focustune')
        || ($prompt =~ /\b(top\s*5|top five|most important|should i (do|work on|tackle)|what (todo|todos) (should|to) i|priorit)/i
            && $prompt =~ /\b(todo|todos|task|tasks|plan|next step|next steps|build)\b/i));
    if ($is_focus) {
        my $tune = $c->model('AI2::FocusTune');
        my $now_epoch = time();
        my ($top, $rbid) = $tune->gather_candidates($c, $now_epoch);
        my @plan_docs = $tune->plan_docs($c);
        my ($system, $user_prompt) = $tune->build_prompt($c, $top, \@plan_docs);

        # Honor an explicit model from the dropdown; otherwise require one via
        # the UI (no silent default). If none supplied, surface a clear error.
        my $req_model = $model || '';
        unless ($req_model) {
            my $payload = $self->_persist_early_chat($c, {
                success         => 0,
                error           => 'Select a model',
                detail          => 'The Focus-Tune agent needs an explicit model (no default). Pick one in the chat model dropdown.',
                agent_id        => 'focustune',
                provider        => 'ai2-focustune',
                conversation_id => $conversation_id,
                thinking        => [],
            }, %early_persist_ctx);
            $c->res->body(encode_json($payload));
            return;
        }
        my $can_select = 0;
        my $roles = $c->session->{roles} || [];
        $roles = [split(/\s*,\s*/, $roles)] unless ref $roles;
        $can_select = grep { $_ =~ /^(admin|developer|editor)$/i } @$roles ? 1 : 0;

        my $raw = $tune->run_one($c, { name => $req_model }, $system, $user_prompt, $can_select);
        my $parsed = $tune->parse_result($c, $raw, $top, $rbid, $now_epoch);
        my $payload = $self->_persist_early_chat($c, {
            %$parsed,
            agent_id        => 'focustune',
            provider        => $parsed->{provider} // 'ai2-focustune',
            conversation_id => $conversation_id,
            note => 'Top-5-by-function from the AI Focus-Tune brain (shared with /api/focus/top5). Advisory only - does not reorder or mutate todos.',
        }, %early_persist_ctx);
        $c->res->body(encode_json($payload));
        return;
    }

    # Any other chat image: VisionRead text goes into the normal chat prompt.
    my $image_read;
    if ($image_data) {
        require Comserv::Model::AI2::PhotoIntent;
        my $vi = eval { Comserv::Model::AI2::PhotoIntent->new->describe_image($c,
            image_data => $image_data, image_mime => $image_mime, prompt => $prompt) } || {};
        if ($vi->{ok}) {
            $prompt = Comserv::Model::AI2::PhotoIntent->new->prompt_with($prompt, $vi);
        }
        $image_read = { engine => $vi->{engine}, error => ($vi->{ok} ? undef : ($vi->{error} || $@ || 'vision failed')) };
    }

    # Daily Planning context (todo #2840 phase 1): server-built, read-only.
    # Guests never get it. Any client-supplied todo list is ignored by the builder.
    # Feature flag: $c->config->{AI2}{daily_plan_context}{enabled}, default ON
    # (same // 1 pattern as HerbsThenWeb). Set that key to 0 to turn it off.
    # $page_path was set from the JSON body ($json_data->{page_path}) earlier in chat().
    $page_path = $json_data->{page_path} // $page_path // '';
    my $daily_plan_context = '';
    my $wants_daily_plan = eval {
        require Comserv::Model::AI2::DailyPlanContext;
        Comserv::Model::AI2::DailyPlanContext->request_wants_daily_plan(
            context   => $json_data->{context},
            page_path => $page_path,
        );
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'ai2_chat', "DailyPlanContext request_wants_daily_plan failed: $@");
        $wants_daily_plan = 0;
    }
    if (!$is_guest_chat && $wants_daily_plan) {
        my $built = eval {
            require Comserv::Model::AI2::DailyPlanContext;
            my $date = $json_data->{date};
            if (!$date) {
                $date = Comserv::Model::AI2::DailyPlanContext->date_from_page_path($page_path);
            }
            Comserv::Model::AI2::DailyPlanContext->context_for_chat($c, date => $date,
                todos => $json_data->{todos});    # ignored on purpose
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'ai2_chat', "DailyPlanContext build failed: $@");
        } elsif ($built && $built->{ok} && $built->{context}) {
            $daily_plan_context = $built->{context};
        } elsif ($built && !$built->{ok} && ($built->{reason} // '') !~ /^(?:disabled|guest)$/) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'ai2_chat', "DailyPlanContext build not ok: " . ($built->{reason} // 'unknown'));
        }
    }

    my $result = try {
        $c->model('AI2::Chat')->process($c,
            prompt          => $prompt,
            model           => $model,
            history         => $history,
            agent_id        => $agent_id,
            system          => $system,
            daily_plan_context => $daily_plan_context,
            ($guest_page_context ? (page_context => $guest_page_context) : ()),
            page_path       => $page_path,
            page_title      => $page_title,
            page_content    => $page_content,
            page_links      => $page_links,
            use_search      => $use_search,
            lookup_name     => $json_data->{lookup_name},
            conversation_id => $conversation_id,
            project_id      => $project_id,
            task_id         => $task_id,
            audio_file_id      => $audio_file_id,
            transcript_file_id => $transcript_file_id,
            skip_role_prompt   => $skip_role_prompt,
            skip_app_writes    => ($editor_skip_writes || $is_guest_chat) ? 1 : 0,
            surface            => $editor_skip_writes ? 'editor' : 'chat',
            phase              => $editor_phase,
            route              => $json_data->{route} || '',
            user_picked        => $json_data->{user_picked} ? 1 : 0,
            grounding          => $json_data->{grounding},   # off|shadow|enforce (Model::AI2::Grounding)
            creative           => $json_data->{creative} ? 1 : 0,
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'ai2_chat', "Chat process threw: $_");
        { success => 0, error => "Chat failed: $_" };
    };

    $result //= { success => 0, error => 'No response' };

    # AF-10: last line of defence. If a model still wrote a staff-only path for a
    # guest or member, the whole reply becomes the neutral answer; the trace and
    # citations drop anything that points at a page the requester cannot open.
    if ($access_tier ne 'admin') {
        $result->{response} = Comserv::Util::AI::PageAccess->scrub_reply($access_tier, $result->{response})
            if defined $result->{response};
        $result->{thinking}  = Comserv::Util::AI::PageAccess->scrub_trace($access_tier, $result->{thinking});
        $result->{citations} = Comserv::Util::AI::PageAccess->scrub_citations($access_tier, $result->{citations});
    }

    # Auto web-search / same-origin enrich lives in Model::AI2::Chat::process
    # (so it runs even when this controller is stale under -r).
    $c->res->body(encode_json({
        success          => $result->{success} ? 1 : 0,
        response         => $result->{response} // '',
        model            => $result->{model} // $model,
        provider         => $result->{provider} // '',
        needs_web_search => 0,
        error            => $result->{error},
        conversation_id  => $result->{conversation_id},
        title            => $result->{title},
        created_at       => $result->{created_at},
        thinking         => $result->{thinking} // [],
        todo_action      => $result->{todo_action},
        files_read       => $result->{files_read} || [],
        citations        => $result->{citations} || [],
        grounding        => $result->{grounding},
        fallover         => $result->{fallover},
        fallback         => $result->{fallback},
        fallback_from    => $result->{fallback_from},
        original_model   => $result->{original_model},
        original_error   => $result->{original_error},
        all_exhausted    => $result->{all_exhausted},
        finish_reason    => $result->{finish_reason},
        reply_cut        => $result->{reply_cut} ? 1 : 0,
        ($image_read ? (image_read => $image_read) : ()),
    }));
}

# -------------------------------------------------------------------
# v2 voice pipeline + agentic actions (ported from v1 /ai/* 2026-07-24).
# Thin dispatch: all logic lives in Model::AI2::{Transcribe,Actions}.
# -------------------------------------------------------------------

# Neutral "not found" chat reply (AF-10). Same shape as a normal answer.
sub _neutral_chat_reply {
    my ($self, $c) = @_;
    require Comserv::Util::AI::PageAccess;
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1, response => Comserv::Util::AI::PageAccess->neutral_reply,
        model => '', provider => '', needs_web_search => 0, error => undef,
        thinking => [], files_read => [], citations => [],
    }));
}

# POST /ai2/nav_resolve {query, candidates?:[{label,url}], strict?:1}
# The browser proposes (its own page links); the server approves. Returns only
# pages the requester may open, as site paths. Nothing else is ever navigated
# to (AF-10). An empty list is the answer for restricted and unknown pages.
sub nav_resolve :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    my $data = {};
    if (($c->request->content_type || '') =~ /application\/json/i) {
        try {
            my $raw = $c->req->can('content') ? $c->req->content : $c->request->body;
            $raw = do { local $/; <$raw> } if ref($raw);
            $data = decode_json($raw) if $raw && length($raw);
        } catch { $data = {} };
    }
    $data = {} unless ref $data eq 'HASH';
    require Comserv::Util::AI::PageAccess;
    my $PA   = 'Comserv::Util::AI::PageAccess';
    my $tier = $PA->tier($c);
    my $q    = defined $data->{query} && !ref $data->{query} ? substr($data->{query}, 0, 300) : '';
    my @own = grep { defined && length } (
        eval { $c->req->uri->host },
        map { my $h = eval { $c->req->header($_) }; defined $h ? (split /\s*,\s*/, $h)[0] : () } qw(Host X-Forwarded-Host),
    );
    s/:\d+$// for @own;
    my %cand = map { $_->{url} => $_ } @{ $PA->approve_candidates($tier, [ grep { ref $_ eq 'HASH' } @{ ref $data->{candidates} eq 'ARRAY' ? $data->{candidates} : [] } ], \@own) };
    my @matches = values %cand;
    push @matches, grep { !$cand{ $_->{url} } } @{ $PA->resolve_nav($tier, $q, strict => ($data->{strict} ? 1 : 0)) };
    @matches = @matches[0 .. 7] if @matches > 8;
    $c->response->body(encode_json({ success => 1, matches => \@matches }));
}

# POST /ai2/transcribe — audio upload -> whisper background job (job_id).
sub transcribe :Local :Args(0) {
    my ($self, $c) = @_;
    $c->model('AI2::Transcribe')->run($c);
}

# GET /ai2/transcribe_status?job_id= — poll; on done returns transcript
# + archives audio/transcript File rows.
sub transcribe_status :Local :Args(0) {
    my ($self, $c) = @_;
    $c->model('AI2::Transcribe')->status($c);
}

# -------------------------------------------------------------------
# Beekeeping voice endpoints (2026-07-25).
# Thin dispatch to Model::AI2::Beekeeping (domain logic). The actual
# whisper transcription is performed by /ai2/transcribe (which reads the
# hive_id/inspection_id form fields and persists to voice_transcripts +
# an editable inspection draft). These two endpoints cover the form-side
# operations: fetch hives for the selected yard, and save the edited draft.
# -------------------------------------------------------------------

# GET /ai2/apiary_voice_hives?yard_id= — JSON list of hives for the voice form.
sub apiary_voice_hives :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');

    unless ($c->session->{username}) {
        $c->response->status(401);
        $c->response->body(encode_json({ success => 0, error => 'Authentication required' }));
        return;
    }

    my $yard_id = int($c->request->param('yard_id') || 0);
    my @hives;
    try {
        my $schema = $c->model('DBEncy');
        my $rs = $schema->resultset('Hive');
        my $search = $yard_id ? { yard_id => $yard_id } : {};
        @hives = map { { id => $_->id, label => ($_->hive_number // '') . ($_->queen_code ? ' (' . $_->queen_code . ')' : '') } }
                 $rs->search($search, { order_by => 'hive_number' })->all;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'apiary_voice_hives', "$_");
    };

    $c->response->body(encode_json({ success => 1, hives => \@hives }));
}

# POST /ai2/apiary_voice_save — save the edited inspection draft (from the
# voice form). Delegates to AI2::Beekeeping->update_inspection.
sub apiary_voice_save :Local :Args(0) {
    my ($self, $c) = @_;
    if ($c->request->method ne 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    $c->model('AI2::Beekeeping')->update_inspection($c);
}

# POST /ai2/action — agentic write actions (create_inspection, create_hive,
# create_yard, create_queen, todos, projects, helpdesk...).
sub action :Local :Args(0) {
    my ($self, $c) = @_;
    $c->model('AI2::Actions')->perform($c);
}


# -------------------------------------------------------------------
# AI2 editor Review panel — list/create worktrees (admin or developer).
# Create-only; merge/push remain on /admin/git (admin-gated).
# Reuses Comserv::Util::Git->create_worktree / list_worktrees (same validation
# as POST /admin/git/create_worktree).
# -------------------------------------------------------------------

# GET /ai2/git_worktrees
# Prefer build_worktree_list (worktrees.json) — same source as the Git dashboard.
# list_worktrees(porcelain) currently mis-parses "branch refs/heads/..." lines.
sub git_worktrees :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    return unless $self->_ai2_require_editor_role($c);

    my $git = Comserv::Util::Git->new(logging => $self->logging);
    my $raw = eval { $git->build_worktree_list() } || [];
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'git_worktrees', "$@");
        $c->response->body(encode_json({ success => 0, error => 'Failed to list worktrees' }));
        return;
    }

    # Shape expected by ai2editor/git-review.js
    my @wts = map {
        my $name = $_->{name} // '';
        {
            branch  => $name,
            port    => $_->{port},
            label   => $_->{label} // $name,
            path    => $_->{cmd},
            ahead   => 0,
            behind  => 0,
            is_main => ($name eq 'main' || $name eq 'master') ? 1 : 0,
        }
    } @$raw;

    $c->response->body(encode_json({ success => 1, worktrees => \@wts }));
}

# POST /ai2/git_create_worktree  (branch, parent=main, label, url)
sub git_create_worktree :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    return unless $self->_ai2_require_editor_role($c);

    unless (($c->request->method || '') eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $p      = $c->req->params;
    my $branch = $p->{branch} // '';
    my $parent = $p->{parent} // 'main';
    my $label  = $p->{label}  // $branch;
    my $url    = $p->{url}    // '/planning/daily';
    $label = $branch if !defined $label || $label eq '';

    unless ($branch) {
        $c->response->body(encode_json({ success => 0, error => 'branch is required' }));
        return;
    }

    my $git = Comserv::Util::Git->new(logging => $self->logging);
    my $res = $git->create_worktree($c, $branch,
        { parent => $parent, label => $label, url => $url });

    $self->logging->log_with_details(
        $c, $res->{success} ? 'info'
            : ($res->{error} && $res->{error} =~ /valid branch name/i) ? 'warn'
            : 'error', __FILE__, __LINE__,
        'git_create_worktree',
        "user=" . ($c->session->{username} // '') .
        " branch='$branch' parent='$parent' port=" . ($res->{port} // '?') .
        ($res->{error} ? " error=$res->{error}" : '')
    );

    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        branch  => $branch,
        port    => $res->{port},
        path    => $res->{path},
        cmd     => $res->{cmd},
        ($res->{error} ? (error => $res->{error}) : ()),
    }));
}

# -------------------------------------------------------------------
# Hermes Run — auto-pick Desktop-vs-CLI and run a prompt.
#
# POST /ai2/hermes_run
# JSON body: { prompt, prefer: "auto"|"desktop"|"cli" }
# Response:  { success, mode, message, output?, dashboard_url?,
#              launch_hint?, error? }
#
# Auth: admin or developer only (same as the rest of AI2 editor endpoints).
# Timeout: ~180s. Non-fatal errors return JSON, never a 500 HTML page.
# -------------------------------------------------------------------
sub hermes_run :Local :Args(0) {
    my ($self, $c) = @_;

    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);

    # Parse JSON body (Catalyst often gives a filehandle — slurp like /ai2/chat)
    my $body = {};
    try {
        if ($c->req->can('data') && ref($c->req->data) eq 'HASH' && %{$c->req->data}) {
            $body = $c->req->data;
        } else {
            my $raw = $c->req->can('content') ? $c->req->content : $c->req->body;
            $raw = do { local $/; <$raw> } if ref($raw);
            $body = decode_json($raw) if defined $raw && length $raw;
        }
    } catch { };
    $body = {} unless ref($body) eq 'HASH';

    # Also accept form/query fallbacks (same idea as token_login)
    my $prompt = $body->{prompt}
              // $c->req->param('prompt')
              // '';
    $prompt = '' unless defined $prompt;
    $prompt =~ s/^\s+|\s+$//g;
    unless (length $prompt) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'prompt is required' }));
        return;
    }

    my $prefer = $body->{prefer} // 'auto';
    $prefer = 'auto' unless $prefer =~ /^(auto|desktop|cli)$/;

    # --- Resolve the aisystem worktree git root ---
    # Use worktrees.json base_dir + "aisystem" branch. Fallback to the
    # known aisystem path. hermes chat must run from the git root so it
    # reads its own .hermes.md (never -w for Comserv worktrees).
    my $aisystem_root = '/home/shanta/.comserv/worktrees/aisystem/Comserv';
    try {
        my $wt_config = Comserv::Util::Git->build_worktree_list();
        for my $b (@$wt_config) {
            if ($b->{name} && lc($b->{name}) eq 'aisystem' && $b->{cmd}) {
                if ($b->{cmd} =~ m{cd\s+(/\S+?)/Comserv\s*&&}) {
                    my $d = $1;
                    $aisystem_root = $d if -d $d;
                }
                last;
            }
        }
    } catch { };

    my $mode      = 'cli';
    my $desktop_url = '';
    my $launch_hint = '';

    # --- Probe browser dashboard (:9119), NOT Electron Desktop ---
    # "auto" must not treat a running Hermes Electron app as the dashboard
    # (that caused AI Editor to chase Desktop login instead of /sessions).
    if ($prefer eq 'desktop' || $prefer eq 'auto') {
        # Probe loopback (this host always reaches 127.0.0.1). Return a
        # browser URL on the same hostname the editor was opened with
        # (localhost, workstation.local, workstation.zero, ZeroTier IP).
        my $req_host = eval { $c->req->uri->host } || '127.0.0.1';
        $req_host =~ s/:\d+$//;
        $req_host = '127.0.0.1' unless $req_host;
        $desktop_url = $ENV{HERMES_DASHBOARD_URL}
                    || ($c->config->{hermes_dashboard_url} // '')
                    || ("http://${req_host}:9119/chat");

        my $dashboard_reachable = 0;
        eval {
            require LWP::UserAgent;
            my $ua = LWP::UserAgent->new(timeout => 2, max_redirect => 0);
            my $res = $ua->get('http://127.0.0.1:9119/chat');
            my $code = $res ? $res->code : 0;
            $dashboard_reachable = 1 if $code && $code >= 200 && $code < 500;
        };

        if ($dashboard_reachable) {
            $mode = 'desktop';  # kept for API compat; means browser dashboard
            $launch_hint = "Open dashboard: $desktop_url (not hermes desktop Electron)";
        } elsif ($prefer eq 'desktop') {
            $mode = 'cli';
            $launch_hint = "Dashboard not reachable at $desktop_url — fell back to CLI";
        }
    }

    # --- CLI fallback ---
    my $output    = '';
    my $cli_error = '';

    if ($mode eq 'cli') {
        require IPC::Run3;
        my $out = '';
        my $err = '';
        my @cmd = ('/home/shanta/.local/bin/hermes', 'chat', '-q', $prompt, '--oneshot');

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
            'hermes_run', "CLI mode: running hermes chat in $aisystem_root");

        eval {
            chdir $aisystem_root;
            local $SIG{ALRM} = sub { die "TIMEOUT\n" };
            alarm 180;
            IPC::Run3::run3(\@cmd, \undef, \$out, \$err);
            alarm 0;
        };
        my $eval_err = $@;

        if ($eval_err && $eval_err eq "TIMEOUT\n") {
            $cli_error = 'Command timed out after 180s';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'hermes_run', "CLI timeout");
        } elsif ($eval_err) {
            $cli_error = "Execution error: $eval_err";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'hermes_run', "CLI failed: $eval_err");
        }

        $output = $out // '';
        if (length($output) > 8000) {
            $output = substr($output, 0, 8000) . "\n\n[... truncated at 8000 chars ...]";
        }
        if (length($err // '')) {
            $cli_error //= '';
            $cli_error .= "stderr: " . substr($err, 0, 2000) if length $cli_error < 2000;
        }
    }

    my $message = $mode eq 'desktop'
        ? "Dashboard mode — browser UI reachable at  $desktop_url"
        : (length $output)
            ? "CLI mode — hermes chat ran successfully"
            : "CLI mode — hermes chat completed (no output)";

    $c->res->body(encode_json({
        success        => ($mode eq 'cli' && $cli_error && !length $output) ? 0 : 1,
        mode           => $mode,
        message        => $message,
        output         => (length $output)  ? $output : undef,
        dashboard_url  => ($mode eq 'desktop') ? $desktop_url : undef,
        launch_hint    => ($mode eq 'desktop') ? $launch_hint : undef,
        error          => (length $cli_error) ? $cli_error : undef,
    }));
}

# -------------------------------------------------------------------
# POST /ai2/hermes_start_desktop
# Actually launch Hermes Desktop Electron with aisystem --cwd.
# Opens on the workstation display (DISPLAY), not in the browser.
# Auth: editor/admin/developer. Non-blocking spawn.
# -------------------------------------------------------------------
sub hermes_start_desktop :Local :Args(0) {
    my ($self, $c) = @_;

    $c->res->content_type('application/json');
    return unless $self->_ai2_require_editor_role($c);

    my $aisystem_root = '/home/shanta/.comserv/worktrees/aisystem/Comserv';
    try {
        my $wt_config = Comserv::Util::Git->build_worktree_list();
        for my $b (@$wt_config) {
            if ($b->{name} && lc($b->{name}) eq 'aisystem' && $b->{cmd}) {
                if ($b->{cmd} =~ m{cd\s+(/\S+?)/Comserv\s*&&}) {
                    my $d = $1;
                    $aisystem_root = $d if -d $d;
                }
                last;
            }
        }
    } catch { };

    unless (-d $aisystem_root) {
        $c->res->status(500);
        $c->res->body(encode_json({
            success => 0,
            error   => "aisystem worktree not found: $aisystem_root",
        }));
        return;
    }

    my $hermes_bin = '/home/shanta/.local/bin/hermes';
    $hermes_bin = 'hermes' unless -x $hermes_bin;

    # Already running?
    my $already = 0;
    my $pids = '';
    if (open my $ph, '-|', 'pgrep', '-af', 'hermes.*desktop|Hermes.*Desktop|apps/desktop') {
        local $/;
        $pids = <$ph> // '';
        close $ph;
        $already = 1 if $pids =~ /\d+/ && $pids !~ /pgrep/;
    }

    my $cmd = "$hermes_bin desktop --skip-build --cwd "
            . quotemeta($aisystem_root);
    my $launch_hint = "hermes desktop --skip-build --cwd $aisystem_root";

    if ($already) {
        $c->res->body(encode_json({
            success     => 1,
            started     => 0,
            already     => 1,
            cwd         => $aisystem_root,
            launch_hint => $launch_hint,
            message     => 'Hermes Desktop already appears to be running on the workstation. '
                         . 'Use that window (aisystem cwd if started with --cwd). '
                         . 'This is not a browser page.',
            note        => 'Desktop opens on the workstation screen, not in your remote browser.',
        }));
        return;
    }

    my $log = '/tmp/hermes-desktop-aisystem.log';
    my $display = $ENV{DISPLAY} || ':0';
    my $spawn_err = '';
    eval {
        # Detach so Starman is not blocked; inherit user session display when possible.
        my $full = "DISPLAY=$display "
                 . "HERMES_DESKTOP_CWD=" . quotemeta($aisystem_root) . " "
                 . "nohup $cmd >> " . quotemeta($log) . " 2>&1 &";
        my $rc = system('/bin/bash', '-lc', $full);
        if ($rc != 0) {
            $spawn_err = "spawn exit status $rc";
        }
    };
    if ($@ || $spawn_err) {
        $c->res->status(500);
        $c->res->body(encode_json({
            success => 0,
            error   => $spawn_err || "$@",
            cwd     => $aisystem_root,
            launch_hint => $launch_hint,
            log     => $log,
        }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'hermes_start_desktop', "Spawned Desktop cwd=$aisystem_root DISPLAY=$display");

    $c->res->body(encode_json({
        success     => 1,
        started     => 1,
        already     => 0,
        cwd         => $aisystem_root,
        display     => $display,
        launch_hint => $launch_hint,
        log         => $log,
        message     => 'Started Hermes Desktop with aisystem worktree. '
                     . 'Look for the Electron window on the workstation (DISPLAY). '
                     . 'Remote browsers will not show Desktop — use the workstation screen or Hermes CLI in a terminal.',
        note        => 'Desktop ≠ browser dashboard. For browser UI use hermes dashboard separately.',
    }));
}

# -------------------------------------------------------------------------
# Org usage JSON — lives here so Starman -r can reload it. Controller::AI.pm
# is too large to reload; Controller::AI::Usage is a new file the current
# :4006 process never loaded. Canonical home remains AI::Usage; this Local
# action is the live bridge. Do not add more usage HTML to this file.
#   GET /ai2/usage_live
# -------------------------------------------------------------------------
sub usage_live :Local :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    unless ($is_local || $c->session->{user_id}) {
        $c->response->body(encode_json({ success => JSON::false, error => 'login required' }));
        return;
    }
    my $org = eval {
        require Comserv::Model::AI2::UsageMonitor;
        my $days    = $c->req->param('days') || 14;
        my $prov_f  = $c->req->param('provider') || '';
        my $site_f  = $c->req->param('site_id')  || '';
        my $model_f = $c->req->param('model') || '';
        Comserv::Model::AI2::UsageMonitor->new->org_summary($c,
            days => $days, provider => $prov_f, site_id => $site_f, model => $model_f);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'usage_live', "$@");
        $c->response->body(encode_json({ success => JSON::false, error => 'summary failed' }));
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'usage_live',
        'org_calls=' . (($org->{org_totals} || {})->{calls} // 0)
        . ' hermes_tokens=' . ((($org->{hermes} || {})->{totals} || {})->{tokens} // 0));
    # Same org.fallover key and access rule as /ai/usage_live (AISYSTEM plan §5e).
    my $uc = eval { $c->controller('AI::Usage') };
    if ($uc && $uc->can('_can_see_fallover') && $uc->_can_see_fallover($c)) {
        $org->{fallover} = eval {
            Comserv::Model::AI2::UsageMonitor->new->fallover_summary($c, days => ($c->req->param('days') || 14));
        } || { errors => [ 'fallover summary failed: ' . ($@ || 'unknown') ] };
    }
    $c->response->body(encode_json({ success => JSON::true, org => $org }));
}

# Dev-workstation gate used by editing_widget_popup. _is_shanta_editor is
# no longer the popup's access check (admin or developer via
# _ai2_require_editor_role is); the helper is kept so any leftover caller
# still compiles.
sub _is_shanta_editor {
    my ($self, $c) = @_;
    my $auth = Comserv::Util::AdminAuth->new();
    return 1 if $auth->is_csc_admin($c);
    my $username = $c->session->{username} || ($c->user ? $c->user->username : '') || '';
    return 1 if lc($username) eq 'shanta';
    if ($self->_is_dev_mode($c)) {
        return 1 if $c->stash->{is_admin};
        return 1 if $auth->check_admin_access($c, 'shanta_editor');
    }
    return 0;
}

sub _is_dev_mode {
    my ($self, $c) = @_;
    return 1 if $c->config->{developer_mode};
    return 1 if $ENV{CATALYST_DEBUG};
    my $hostname = eval { Comserv::Util::SystemInfo::get_server_hostname() };
    if ($@) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            '_is_dev_mode', "hostname lookup failed: $@");
        $hostname = '';
    }
    $hostname //= '';
    return 1 if $hostname =~ /workstation|localhost/i;
    return 1 if ($ENV{SYSTEM_IDENTIFIER} || '') =~ /^(dev|development|workstation)/i;
    return 0;
}

__PACKAGE__->meta->make_immutable;

1;

__END__

=head1 NAME

Comserv::Controller::AI2 - Clean thin Controller for AI functionality

=cut