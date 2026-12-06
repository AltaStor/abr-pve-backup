#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The "abr" storage: what PVE learns about it, the restore point names it takes, and that it lists, removes and prunes
# nothing, since AltaStor keeps the restore points.

use strict;
use warnings;

use Test::More;

use PVE::Storage;
use PVE::Storage::Custom::AbrPlugin;

my $plugin = 'PVE::Storage::Custom::AbrPlugin';

subtest 'what PVE learns about the storage' => sub {
    is($plugin->type(), 'abr', 'type');
    ok($plugin->plugindata()->{features}->{'backup-provider'}, 'a backup provider storage');
    is_deeply($plugin->properties(), {}, 'no properties of its own');
    ok(!exists($plugin->options()->{path}), 'no path');
    is_deeply([$plugin->status()], [0, 0, 0, 1], 'active, with no usage');
};

subtest 'storage API version' => sub {
    local $PVE::Storage::APIVER = 13;
    is($plugin->api(), 13, 'the node\'s version within the tested range');
    $PVE::Storage::APIVER = 17;
    is($plugin->api(), 17, 'PVE 9.3\'s version, the newest tested');
    $PVE::Storage::APIVER = 18;
    is($plugin->api(), 17, 'the newest tested version on a newer node');
    $PVE::Storage::APIVER = 10;
    is($plugin->api(), 17, 'and on an older node, which then refuses the plugin');
};

subtest 'restore point names' => sub {
    is_deeply([$plugin->parse_volname('backup/9002/qemu-1795467995')], ['backup', '9002/qemu-1795467995', '9002'],
              'backup/<vmid>/qemu-<ctime>');
    for my $volname ('backup/9002/qemu-', 'backup/99/qemu-1795467995', 'backup/9002/lxc-1795467995',
                     'backup/9002/qemu-1795467995/x', '9002/vm-9002-disk-0', 'backup/../qemu-1') {
        eval { $plugin->parse_volname($volname) };
        like($@, qr/unable to parse AltaStor volume name/, "refused: $volname");
    }
};

subtest 'nothing of a restore point is on the node' => sub {
    eval { $plugin->path({}, 'backup/9002/qemu-1795467995', 'abr') };
    like($@, qr/has no path on the node/, 'no path');
    eval { $plugin->volume_size_info({}, 'abr', 'backup/9002/qemu-1795467995') };
    like($@, qr/has no size on the node/, 'no size');
    is_deeply($plugin->list_volumes('abr', {}, undef, ['backup']), [], 'no restore points listed');
};

subtest 'AltaStor keeps the restore points' => sub {
    eval { $plugin->free_image('abr', {}, 'backup/9002/qemu-1795467995') };
    like($@, qr/removed by AltaStor/, 'not removed');
    my @logged;
    is_deeply($plugin->prune_backups({}, 'abr', { 'keep-last' => 1 }, 9002, 'qemu', 0, sub { push @logged, $_[1] }), [],
              'nothing pruned');
    like($logged[0], qr/managed by AltaStor/, 'and the task log says why');
    eval { $plugin->update_volume_attribute({}, 'abr', 'backup/9002/qemu-1795467995', 'protected', 1) };
    like($@, qr/no notes or protection/, 'no protection flag');
    eval { $plugin->alloc_image('abr', {}, 9002, 'raw', undef, 1024) };
    like($@, qr/holds no images/, 'no disk images');
};

done_testing();
