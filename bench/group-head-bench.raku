# groupby.head 下推 vs groupby.apply（N+1）的微基准
use Duckula;
use Duckula::Expr;
my $d = duckula;

# 20 个分组 × 1000 行 = 2 万行（apply 的 N+1 在此规模下已经明显慢）
my @rows;
for ^20 -> $g {
    for ^1000 -> $i {
        @rows.push([$g, $i, $i * $g]);
    }
}
my $df = $d.frame(<g id v>, @rows);
say "rows: {$df.elems}, groups: 20";

my $t0 = now;
my $fast = $df.group-by('g').head(1, :order-by<id>);
my $fast-t = now - $t0;
say "head(1): ", $fast-t.fmt('%.3f'), "s, rows: {$fast.rows.elems}";

$t0 = now;
my $slow = $df.group-by('g').apply(-> $sub { $sub.sort-values('id').head(1) });
my $slow-t = now - $t0;
say "apply:   ", $slow-t.fmt('%.3f'), "s, rows: {$slow.rows.elems}";
say "speedup: ", ($slow-t / $fast-t).fmt('%.1f'), "x";
