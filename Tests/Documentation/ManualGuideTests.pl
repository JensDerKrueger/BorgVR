use strict;
use warnings;
use FindBin;
use HTML::TreeBuilder;
use Test::More;

my $root = "$FindBin::Bin/../../html";
for my $page (qw(interface.html index.html macos.html gsc.html mcp.html command-line.html server.html)) {
  my $tree = HTML::TreeBuilder->new;
  $tree->ignore_unknown(0);
  $tree->parse_file("$root/$page");
  my %ids;
  for my $element ($tree->look_down(sub { defined $_[0]->attr('id') })) {
    my $id = $element->attr('id');
    ok(!$ids{$id}++, "$page: unique anchor $id");
  }
  for my $element ($tree->look_down(sub { $_[0]->tag eq 'a' || $_[0]->tag eq 'img' || $_[0]->tag eq 'script' || $_[0]->tag eq 'link' })) {
    my $ref = $element->attr('href') // $element->attr('src');
    next unless defined $ref;
    next if $ref =~ m{^(?:[a-z]+:|//|\?)}i;
    my ($path, $anchor) = split /#/, $ref, 2;
    $path =~ s/\?.*//;
    my $target = length($path) ? "$root/$path" : "$root/$page";
    ok(-f $target, "$page: local resource $ref exists");
    if (defined $anchor && length($anchor) && $target =~ /\.html$/) {
      my $destination = HTML::TreeBuilder->new;
      $destination->ignore_unknown(0);
      $destination->parse_file($target);
      ok($destination->look_down(id => $anchor), "$page: target anchor $ref exists");
      $destination->delete;
    }
  }
  if ($page eq 'interface.html') {
    my @images = $tree->look_down(_tag => 'img', sub { defined $_[0]->attr('data-de-attr') });
    for my $image (@images) {
      ok($image->attr('alt') && $image->attr('data-de-attr'), 'Screenshot has English and German alternative text');
      ok($image->attr('width') && $image->attr('height'), 'Screenshot reserves a stable aspect ratio');
      my %german = map { split /:/, $_, 2 } split /\|/, $image->attr('data-de-attr');
      ok(-f "$root/$german{src}", 'German screenshot exists') if defined $german{src};
    }
  }
  $tree->delete;
}
done_testing;
