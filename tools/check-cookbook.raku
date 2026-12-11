#!/usr/bin/env raku
# 校验 COOKBOOK.md：把书里每个 ```raku 块抽出来真跑一遍。
#
#   raku tools/check-cookbook.raku
#
# 期望结尾：blocks: 98  ok: 98  fail: 0
#
# 做法：先在一个临时目录里造好书里用到的夹具（orders.csv / cities.csv /
# 以及由它们导出的 parquet / json / xlsx / arrow），再把每个块套上 import
# 头、按块内引用的变量补前置声明，逐块 raku 执行；cwd 是夹具目录，所以书里
# 写 orders.csv 这种相对路径可以直接用。任何一块失败都会打印行号与报错的前
# 几行，并以非零码退出。

use v6.d;
use Duckula;
use Duckula::Expr;
use Duckula::SQL;
use Duckula::ExcelWrite;

my Str $repo = $*PROGRAM.IO.parent.parent.absolute;
my IO::Path $doc = $repo.IO.add('COOKBOOK.md');
unless $doc.e { die "找不到 COOKBOOK.md（预期在 $doc）" }

my IO::Path $dir = $*TMPDIR.add("duckula-cook-check-{$*PID}");
$dir.mkdir;
# 别用 LEAVE + rmtree：失败路径上它会盖掉真正的报错（HANDOFF 里的老坑）。
END { try { $dir.rmtree } }

# ---------------------------------------------------------------- 夹具
# 书里的 orders.csv：10 行，amount 是 DOUBLE（因为 120.5），第 9 行 amount 空。
$dir.add('orders.csv').spurt: q:to/CSV/.chomp;
id,city,kind,amount,ts
1,北京,A,120.5,2024-01-01 09:00:00
2,上海,B,80,2024-01-01 09:15:00
3,北京,B,240,2024-01-02 10:30:00
4,广州,A,60,2024-01-02 11:00:00
5,上海,A,300,2024-01-03 09:00:00
6,北京,A,150,2024-01-03 10:00:00
7,广州,B,90,2024-01-04 12:00:00
8,深圳,A,210,2024-01-04 16:00:00
9,上海,C,,2024-01-05 10:00:00
10,北京,C,75,2024-01-06 08:00:00
CSV

# 书里的 cities.csv：4 个城市，深圳故意缺席（left join 会留 NULL）。
$dir.add('cities.csv').spurt: q:to/CSV/.chomp;
city,region
北京,华北
上海,华东
广州,华南
CSV

# CSV 参数透传示例用的分号文件：首行是注释，skip(1) 后两列。
$dir.add('semi.csv').spurt: q:to/CSV/.chomp;
comment: generated for cookbook
1;100
2;250
CSV

my $d = duckula;
my $df = $d.read-csv($dir.add('orders.csv').Str);
$df.to-parquet($dir.add('orders.parquet').Str);
$df.to-json($dir.add('orders.json').Str);
$df.to-excel($dir.add('book.xlsx').Str, :sheet<Orders>);
$df.write-ipc($dir.add('orders.arrow').Str, :format<file>);

# ---------------------------------------------------------------- 抽块
my Str $text = $doc.slurp;
my @blocks;
my Int $line = $text.split("```raku\n")[0].comb(/\n/).elems;
my @parts = $text.split("```raku\n");
for @parts[1..*] -> $p {
    my $idx = $p.index("```");
    next unless $idx.defined;
    my Str $body = $p.substr(0, $idx);
    $line = $line + 1;
    @blocks.push: { :body($body), :line($line) };
    $line = $line + $body.comb(/\n/).elems;
}

sub declares(Str $body, Str $name --> Bool) {
    my Str $sq = $body.subst(' ', '', :g);
    $sq.contains('my$' ~ $name ~ '=') || $sq.contains('my$' ~ $name ~ '$');
}

my @imports = ('use v6.d;', 'use Duckula;', 'use Duckula::Expr;',
              'use Duckula::SQL;', 'use Duckula::ExcelWrite;');

my %ok;
my %fail;
my $i = 0;
for @blocks -> %b {
    $i++;
    my Str $body = %b<body>;
    my Str $stem = "blk-{$i}";
    my @defs;
    @defs.push("my \$dir = '$($dir.absolute)'.IO;") if $body.contains('$dir') && !declares($body, 'dir');
    @defs.push('my $d = duckula;') if $body.contains('$d') && !declares($body, 'd');
    if (($body.contains('$df') || ($body.contains('$s') && !declares($body, 's'))) && !declares($body, 'df')) {
        @defs.push('my $d = duckula;') if !declares($body, 'd') && !@defs.grep({ $_ eq 'my $d = duckula;' }).elems;
        @defs.push('my $df = $d.read-csv("orders.csv");');
    }
    @defs.push('my $s = $df.column("amount");') if $body.contains('$s') && !declares($body, 's');
    @defs.push('my $ix = $df.set-index("id").column("amount");') if $body.contains('$ix') && !declares($body, 'ix');
    @defs.push('my $csv = "orders.csv";') if $body.contains('$csv') && !declares($body, 'csv');
    @defs.push('my $l = $d.scan-csv("orders.csv");') if $body.contains('$l') && !declares($body, 'l');
    @defs.push('my $lists = $d.sql(q{select 1 as id, [\'a\',\'b\']::VARCHAR[] as tags});') if $body.contains('$lists') && !declares($body, 'lists');
    @defs.push('my $cities = $d.read-csv("cities.csv");') if $body.contains('$cities') && !declares($body, 'cities');
    for ('out_csv', 'out_parquet', 'out_json', 'book', 'ipc') -> $v {
        my Str $file = $v eq 'ipc' ?? 'blk-out.arrows' !! "blk-out.{$v}";
        @defs.push("my \${$v} = '{$file}';") if $body.contains("\${$v}") && !declares($body, $v);
    }
    @defs.push('my $path = "blk-out.duckdb";') if $body.contains('$path') && !declares($body, 'path');
    @defs.push('my $db = "blk-out.duckdb";') if $body.contains('$db') && !declares($body, 'db');

    my Str $src = @imports.join("\n") ~ "\n" ~ @defs.join("\n") ~ "\n" ~ $body;
    my IO::Path $script = $dir.add("{$stem}.raku");
    $script.spurt($src);

    my IO::Path $out = $dir.add("{$stem}.out");
    my IO::Path $err = $dir.add("{$stem}.err");
    my $rc = run($*EXECUTABLE, '-I', $repo.IO.add('lib').Str, $script.Str,
                 :cwd($dir), :out($out.open(:w)), :err($err.open(:w))).exitcode;

    if $rc == 0 {
        %ok{$stem} = %b<line>;
        next;
    }
    my Str $e = $err.e ?? $err.slurp !! '';
    my @lines = $e.lines;
    my Str $head = @lines.elems ?? @lines[0..^min(3, @lines.elems)].join(' | ') !! "(无 stderr)";
    %fail{$stem} = "line={%b<line>} :: {$head}";
}

say "blocks: {$i}  ok: {%ok.elems}  fail: {%fail.elems}";
for %fail.sort(*.key) -> $p {
    say "FAIL {$p.key} {$p.value}";
}
exit(%fail.elems ?? 1 !! 0);
