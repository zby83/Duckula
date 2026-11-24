use v6.d;
use DB::DuckDB;

#| DuckDB ColumnView 类型 → 解码目标：
#|   0 = 原样（已经是 Raku 原生或不需要转换）
#|   1 = Int（HUGEINT / BIGINT / INTEGER / SMALLINT / TINYINT + 无符号版）
#|   2 = Rat（DECIMAL / NUMERIC）
#|   3 = 嵌套（LIST / ARRAY / STRUCT / MAP / UNION / ENUM ——
#|       需要 DB::DuckDB 1.4.0 的 ColumnView.to-list(:typed) 拿真值）
sub type-decode-kind(Str $t-raw --> Int) is export {
    my Str $t = $t-raw.uc;

    if $t.starts-with('LIST') || $t.starts-with('ARRAY')
       || $t.starts-with('STRUCT') || $t.starts-with('MAP')
       || $t.starts-with('UNION')  || $t.starts-with('ENUM') {
        return 3;   # 嵌套：DB::DuckDB 1.4.0 ColumnView.to-list(:typed) 给真值
    }

    if $t.starts-with('DECIMAL') || $t.starts-with('NUMERIC') {
        return 2;   # Rat
    }

    # 整数族：HUGEINT / BIGINT / INTEGER / INT4 / SMALLINT / TINYINT
    # + 各自无符号版（UHUGEINT / UBIGINT / UINTEGER / USMALLINT / UTINYINT）
    if $t.starts-with('UHUGEINT') || $t.starts-with('UBIGINT')
       || $t.starts-with('UINTEGER') || $t.starts-with('USMALLINT')
       || $t.starts-with('UTINYINT')
       || $t eq 'HUGEINT' || $t eq 'BIGINT' || $t eq 'INTEGER'
       || $t eq 'INT4' || $t eq 'SMALLINT' || $t eq 'TINYINT' {
        return 1;   # Int
    }

    return 0;   # 原样（VARCHAR / TIMESTAMP / BOOLEAN / DOUBLE / REAL / ...）
}

#| 单值解码 —— HUGEINT/DECIMAL 列的 ColumnView.at() / to-list() 对
#| 负值仍返回字符串（DB::DuckDB 1.3.1 补码扩展修了内部表示，解码层没改）。
#| 这里把合法数字字符串还原成 Raku 原生类型，已经是原生类型的（BIGINT at()
#| 返回 Int）直接透传。
sub val-decode($raw, Int $kind --> Mu) is export {
    return $raw unless $raw.defined;
    return $raw unless $kind.defined && $kind ~~ Int;
    return $raw if $kind == 0;
    return $raw if $raw !~~ Str;   # 已经是 Raku 原生类型

    if $kind == 2 {
        # Rat：DECIMAL / NUMERIC 字符串
        $raw ~~ /^ '-'? \d+ ['.' \d+]? $/ ?? $raw.Rat !! $raw
    } else {
        # Int：HUGEINT 等整数类字符串
        $raw ~~ /^ '-'? \d+ $/ ?? $raw.Int !! $raw
    }
}

#| 整列解码 —— 给 Frame.!rows-from-views / Series.to-list 批量用。
#|
#| 重要：**不随便调 `.List`** —— DB::DuckDB 的 ColumnView.to-list 已经返回
#| List 了，再调一次 `.List` 会变成 Seq.List（`.raku` 输出带 `$`），
#| 导致和原始 Series.to-list 返回值类型不一致。
sub column-decode($view --> List) is export {
    my Str $t = ($view.type // '').Str;
    my Int $kind = type-decode-kind($t);

    # 嵌套类型（LIST/ARRAY/STRUCT/MAP/UNION/ENUM）—— DB::DuckDB 1.4.0
    # 的 ColumnView.to-list(:typed) 返回真值（List/Hash）。
    if $kind == 3 {
        return $view.to-list(:typed);
    }

    # 原样透传（VARCHAR / TIMESTAMP / BOOLEAN / DOUBLE / REAL / BIGINT / ...）
    return $view.to-list if $kind == 0;

    # 数值需要解码（HUGEINT / DECIMAL）—— view.to-list 对这些列仍返回 Str
    my $vals = $view.to-list;
    $vals.map(-> $x { val-decode($x, $kind) }).List;
}
