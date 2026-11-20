use v6.d;
use Duckula::SQL;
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
