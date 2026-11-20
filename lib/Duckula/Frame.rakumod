use v6.d;
use Duckula::SQL;
use Duckula::Series;
use Duckula::X::Frame;

#| 一张表视图：**真相是 $.relation-sql 这条 SELECT，不是那堆数据**。
#|
#| 这样做的原因（ARCHITECTURE.md §9.7）：
#|   - `$df.sql("... from self ...")` 需要一条能塞进临时视图的 SELECT；
#|   - 链式算子可以直接拼 SQL，不必先把数据搬进 Raku；
#|   - 物化只在真正要数据时发生一次，且结果缓存。
#|
#| 注意：本类的物化结果会消耗 DB::DuckDB::Result 的游标，所以一次性取全
#| 并存进 @!rows。ColumnView 的零拷贝路径留给 Series（阶段 1）。
class Duckula::Frame {
    has $.session is required;
    has Str $.relation-sql is required;

    has $!result;
    has Bool $!materialized = False;
    has @!names;
    has @!rows;

    #| 内部构造：允许把已执行好的 Result 一并交进来，避免二次执行。
    submethod BUILD(:$!session, Str :$relation-sql!, :$result) {
        $!relation-sql = $relation-sql.trim.subst(/ ';' $ /, '').trim;
        $!result = $result;
    }

    method !materialize(--> Nil) {
        return if $!materialized;

        my $res = $!result // $!session.conn.query($!relation-sql);
        @!names = $res.names;          # names 要在结果 alive 时读
        @!rows = $res.arrays.List;     # 游标消耗，取全
        $!result = Nil;
        $!materialized = True;
    }

    #| 列名，顺序与 SELECT 输出一致。
    method names(--> List) {
        self!materialize;
        @!names.List;
    }

    #| 全部行，每行是一个 Array（按 names 顺序）。
    method rows(--> List) {
        self!materialize;
        @!rows.List;
    }

    method elems(--> Int) {
        self!materialize;
        @!rows.elems;
    }

    #| (rows, cols)，对位 pandas 的 df.shape。
    method shape(--> List) {
        (self.elems, self.names.elems);
    }

    #| 取前 $n 行，仍然返回 Frame（SQL 层面加 LIMIT，不搬数据）。
    method head(Int $n = 5 --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => "head() needs a non-negative count, got $n")
            if $n < 0;
        Duckula::Frame.new(
            :$!session,
            relation-sql => "SELECT * FROM ({$!relation-sql}) AS __duckula_head LIMIT $n",
        );
    }

    #| 在当前 Frame 上执行一段 SQL，`self` 指代它自己。
    #| 绑定方式见 Session.sql-on-frame（临时视图，不是子查询）。
    method sql(Str:D $sql, *@args, *%named, Bool :$unsafe = False --> Duckula::Frame) {
        $!session.sql-on-frame(self, $sql, |@args, |%named, :$unsafe);
    }

    #| 取一列，返回 Series（ColumnView 的薄包装，零拷贝）。
    #|
    #| 会重跑一次 relation-sql 以拿到新的 Result —— ColumnView 的指针属于
    #| result，而物化路径已经消耗掉上一个结果集的游标。取的列多了建议改
    #| 用 `.select` 一次取齐，或直接在 SQL 里聚合。
    method column(Str:D $name --> Duckula::Series) {
        my $res = $!session.conn.query($!relation-sql);
        my List $names = $res.names.List;
        my $idx = $names.first($name, :k);

        die Duckula::X::Frame.new(
            reason => "no column named '$name'; available: {$names.join(', ')}"
        ) unless defined $idx;

        my List $views = $res.column-views.List;

        Duckula::Series.new(name => $name, view => $views[$idx], result => $res, frame => self);
    }

    #| 选若干列，返回新的 Frame（SQL 层面只投影这些列）。
    #|
    #| 列名一律过 quote-ident + 白名单（§9.5.3）：
    #|   - quote-ident 保证任何字符都退化成合法标识符；
    #|   - 白名单保证写错的列名当场报错，而不是静默多出一个 NULL 列。
    method select(*@cols --> Duckula::Frame) {
        my @flat = @cols.elems == 1 && @cols[0] ~~ Positional
            ?? @cols[0].List
            !! @cols.List;

        die Duckula::X::Frame.new(reason => 'select() needs at least one column')
            unless @flat.elems;

        my Set $known = self.names.Set;
        my @picked;
        for @flat -> $c {
            my Str $n = $c.Str;
            die Duckula::X::Frame.new(
                reason => "no column named '$n'; available: {self.names.join(', ')}"
            ) unless $known{$n};
            @picked.push: quote-ident($n);
        }

        Duckula::Frame.new(
            :$!session,
            relation-sql => "SELECT {@picked.join(', ')} "
                          ~ "FROM ({$!relation-sql}) AS __duckula_select",
        );
    }

    #| pandas 风格的取列，但用的是 Raku 的 `{}` 而不是 `[]`：
    #|
    #|   $df{'amount'}          -> Series
    #|   $df<amount>            -> 同上
    #|   $df{'city', 'amount'}  -> 两个 Series 的 List（Raku 多值下标语义）
    #|   $df[0]                 -> 第 0 列的 Series（按位置）
    #|
    #| **为什么不是 `$df["amount"]`**：Raku 的 `[ ]` 把下标当位置索引，
    #| 传字符串会先被强转成 Int 而失败（实测 `Cannot convert string to number`）。
    #| 这不是 Duckula 的选择，是语言的 postcircumfix 语义。
    multi method AT-KEY(Str:D $name --> Duckula::Series) {
        self.column($name);
    }

    multi method AT-POS(Int:D $i --> Duckula::Series) {
        my List $names = self.names;
        die Duckula::X::Frame.new(
            reason => "column index $i out of range 0..{$names.elems - 1}"
        ) unless 0 <= $i < $names.elems;
        self.column($names[$i]);
    }

    method gist(--> Str) {
        self!materialize;

        my @cols = @!names;
        return '(empty frame)' unless @cols.elems;

        my @cells = @!rows.map(-> @r { @r.map({ $_.defined ?? $_.Str !! 'NULL' }) });
        my @width = @cols.map({ $_.chars });
        for @cells -> @r {
            for ^@cols.elems -> $i {
                my $w = (@r[$i] // '').chars;
                @width[$i] = $w if $w > @width[$i];
            }
        }

        my Str $out = '';
        $out ~= (@cols Z @width).map({ .[0].fmt("%-{.[1]}s") }).join(' | ') ~ "\n";
        $out ~= (@width.map({ '-' x $_ })).join('-+-') ~ "\n";
        for @cells -> @r {
            $out ~= (@r Z @width).map({ (.[0] // '').fmt("%-{.[1]}s") }).join(' | ') ~ "\n";
        }
        $out;
    }
}
