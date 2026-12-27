# cleanup-scan.sh

リリースアップグレード前に、インストール済みパッケージの依存関係を調べるスキャンツールです。スキャン自体はシステムのパッケージ状態を変更せず、apt-getのシミュレーションだけを実行します。

## 前提

- UbuntuまたはDebianで、aptとdpkgが使えること
- スキャンにroot権限は不要
- 実行に数分かかる場合がある
- 並列数は`JOBS`環境変数で指定する。既定は8

```sh
./cleanup-scan.sh
./cleanup-scan.sh /path/to/out
./cleanup-scan.sh --with-apps
./cleanup-scan.sh --why <pkg>
JOBS=16 ./cleanup-scan.sh
```

## モード

既定モードは、Sectionが`libs`、`devel`、`oldlibs`で、共有ライブラリのファイルを持ち、実行ファイルを含まないパッケージを対象にします。名前が`lib*`であることだけでライブラリとは判定しません。

`--with-apps`はインストール済みパッケージ全体を対象にします。どちらのモードでも、apt-markでmanualとマークされた候補は検証から除外します。除外したパッケージは`03-manual-excluded.txt`に記録します。

`--why`は指定したパッケージの状態、apt-mark、削除時の巻き添え、直接依存者と間接依存者を表示します。依存調査に失敗した場合は、直接・間接の分類を確定せずに失敗したパッケージを示します。

## 候補リストは削除許可ではない

依存関係のシミュレーションで対象自身だけが削除されると判定されても、実行時に読み込まれるライブラリやモジュールまで安全であるとは限りません。`01-dependency-candidates.txt`と`02-dependency-candidates-others.txt`は、目視確認のための候補リストです。そのまま削除するわけにはいきません。

NSS、プラグイン、D-Bus、systemd、cron、udevなどは保護対象に分けます。しかし、実行時ロードをすべての形式で検出することはできません。`Priority: important`のパッケージも手動確認対象にします。`Essential: yes`と`Priority: required`のパッケージは保護します。

## 検出の仕組み

1. dpkgから`${binary:Package}`を中心にインストール状態、Priority、Essential、Sectionを取得します。複数アーキテクチャのパッケージを名前だけで潰さないようにします。
2. apt-cacheの逆引き依存で予備候補を選びます。apt-cacheの失敗は候補を作らず、スキャンを中止します。
3. manualパッケージと保護カテゴリを除外します。ファイル一覧の取得失敗も手動確認に回します。
4. 各候補について`apt-get -s purge`を実行し、`Purg`または`Remv`の行から実際の削除計画を読み取ります。終了コードが0でも、対象自身が削除計画に含まれない場合は失敗として記録します。
5. 巻き添えとシミュレーション失敗を別ファイルに分けます。空の入力を`xargs`で実行しないようにします。
6. 残った候補を一括でシミュレートします。一括コマンドを分割せず、追加削除と予定どおり削除されないパッケージの両方を検査します。

## 出力ファイル

- `00-candidates.txt`: 予備フィルタを通過した候補を、重複なく並べた一覧
- `01-dependency-candidates.txt`: 共有ライブラリと判定した候補。依存関係上の候補であり、削除許可ではない
- `02-dependency-candidates-others.txt`: `--with-apps`で、ライブラリと判定しなかった候補
- `03-manual-excluded.txt`: manualマークのため検証から除外した候補
- `04-stale-manual.txt`: manual候補のうち、現在のリポジトリにインストール版がない可能性があるもの。1行はパッケージ名、バージョン、理由のTab区切り
- `10-collateral.txt`: 他のパッケージも削除される候補と、巻き添えの一覧。Tab区切り
- `11-simulation-errors.txt`: シミュレーション失敗、対象自身の削除漏れ、パッケージ特定失敗など
- `20-runtime-suspect.txt`: 保護カテゴリ、実行時利用の可能性、ファイル一覧取得失敗など。Tab区切りで理由
- `30-rc-configfiles.txt`: 設定ファイルだけが残っているパッケージ
- `40-<ラベル>.txt`: 宣言依存とSONAME文字列の使用状況チェック。走査が不完全な場合はその旨を記録
- `summary.txt`: 件数、概算サイズ、一括検証の警告、aptソースの警告

`04-stale-manual.txt`と`10-collateral.txt`はそのままパッケージ一覧として使えません。削除用に編集する場合は、先頭のパッケージ名だけを別ファイルに取り出します。PPAや手動コンパイルによる導入も版残骸と誤判定されることがあるため、理由を確認します。

## 削除前の確認

候補リストをそのまま`purge`するわけにはいきません。まず、削除したいパッケージ名だけを1行1個で並べた編集済みリストを作ります。`04-stale-manual.txt`を使う場合は、先頭列を取り出した後に不要な行を削除します。

```sh
cut -f1 /path/to/out/04-stale-manual.txt > stale-packages.txt
${EDITOR:-vi} stale-packages.txt
mapfile -t pkgs < stale-packages.txt
if ((${#pkgs[@]} > 0)); then
  apt-get -s purge "${pkgs[@]}"
fi
```

シミュレーションで対象自身と巻き添えを確認してから、同じ配列で実行します。空のリストでは実行しません。

```sh
if ((${#pkgs[@]} > 0)); then
  sudo apt-get purge "${pkgs[@]}"
fi
```

設定ファイルだけの残骸を完全に除去する場合は、別途確認します。

```sh
mapfile -t rc_pkgs < /path/to/out/30-rc-configfiles.txt
if ((${#rc_pkgs[@]} > 0)); then
  sudo dpkg --purge "${rc_pkgs[@]}"
fi
```

削除後は依存関係とアップグレード計画を確認します。

```sh
sudo apt update
sudo apt-get check
sudo apt-get -s full-upgrade
sudo dpkg --audit
```

## 限界

- snap、AppImage、手動コンパイルした実行ファイル、シェルスクリプト、perlやpythonのモジュールなど、dpkgの依存情報に現れない利用を完全には判定できません。
- apt-markのmanual/autoは導入履歴によって変化します。manualを安全の証明には使いません。
- SONAME走査は読み取れないディレクトリがあると不完全になります。その場合は`40-<ラベル>.txt`に警告を出します。
- aptソースの警告は、現在有効なインデックスと`cdrom:`の設定を確認する補助です。PPAや意図的な別リポジトリまで自動で判断しません。
