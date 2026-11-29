<?php
/**
 * 文件作用：控制台命令 app/*：安装数据库（app/install）、数据审计（app/audit）、导出数据库字典等。
 */
declare(strict_types=1);
namespace app\commands;
use app\models\{User,Role};
use Yii;
use yii\console\Controller;
use yii\db\Connection;
final class AppController extends Controller
{
    public function actionInstall(): int
    {
        $database=(string)env('DB_DATABASE','worldcup_universe');
        if (!preg_match('/^[a-zA-Z0-9_]+$/',$database)) { $this->stderr("Invalid database name.\n"); return 1; }
        $server=new Connection(['dsn'=>'mysql:host='.env('DB_HOST','127.0.0.1').';port='.env('DB_PORT','3306'), 'username'=>env('DB_USERNAME','root'),'password'=>env('DB_PASSWORD',''),'charset'=>'utf8mb4']);
        $sql=(string)file_get_contents(Yii::getAlias('@app/data/install.sql'));
        $sql=str_replace('`worldcup_universe`','`'.$database.'`',$sql);
        $parser=new \app\services\SqlFileService();
        foreach ($parser->statements($sql) as $statement) { $server->createCommand($statement)->execute(); }
        $server->close();
        if (Yii::$app->runAction('migrate/up',['interactive'=>false])!==0) { return 1; }
        $seed=Yii::getAlias('@app/data/sports-seed.sql');
        $emptySports=!(\app\models\Team::find()->exists() || \app\models\Player::find()->exists() || \app\models\MatchGame::find()->exists());
        if(is_file($seed) && $emptySports) { Yii::$app->db->transaction(function()use($parser,$seed) { foreach($parser->statements((string)file_get_contents($seed)) as $statement) { Yii::$app->db->createCommand($statement)->execute(); } }); }
        elseif(!$emptySports) { $this->stdout("Existing sports records detected; bundled seed skipped.\n"); }
        foreach (['admin'=>'管理员','user'=>'普通用户'] as $name=>$label) { Yii::$app->db->createCommand()->upsert('roles',['name'=>$name,'label'=>$label],false)->execute(); }
        foreach (['match'=>'比赛内容','tactics'=>'战术分析','team'=>'球队动态','fan'=>'球迷内容','entertainment'=>'娱乐内容','fanmade'=>'二创内容'] as $slug=>$name) { Yii::$app->db->createCommand()->upsert('tags',['slug'=>$slug,'name_cn'=>$name],false)->execute(); }
        if (Yii::$app->runAction('news/configure') !== 0) { return 1; }
        // 初始数据里停用来源的旧新闻转为草稿，前台只显示当前启用来源的足球新闻
        if (Yii::$app->runAction('news/curate') !== 0) { return 1; }
        // 把随仓库提交到 data/team、data/personal 的作业文件登记到后台“课程交付”
        if ($this->actionCourseworkSync() !== 0) { return 1; }
        // 新安装的网站补上成员头像和自我介绍（只填空字段）
        if ($this->actionTeamProfiles() !== 0) { return 1; }
        $this->stdout("Schema and native Yii2 migrations installed; existing records preserved.\n");
        $result=$this->actionAdmin(); if($result===0) { $this->actionWelcome(); } return $result;
    }
    /** php yii app/coursework-sync：同步 data/team、data/personal 目录与“课程交付”表 */
    public function actionCourseworkSync(): int
    {
        $r=\app\services\CourseworkLibrary::syncFolder();
        $this->stdout("PASS coursework sync: {$r['added']} added, {$r['removed']} removed.\n");
        return 0;
    }
    /** php yii app/team-profiles：按 config/team-profiles.php 补上成员头像和自我介绍，已有内容不覆盖 */
    public function actionTeamProfiles(): int
    {
        $profiles=require Yii::getAlias('@app/config/team-profiles.php'); $filled=0;
        foreach ($profiles as $studentNo=>$profile) {
            $member=\app\models\TeamMember::findOne(['student_no'=>(string)$studentNo]); if (!$member) { continue; }
            foreach (['photo_url','self_introduction'] as $field) {
                if (trim((string)$member->$field)==='' && !empty($profile[$field])) { $member->$field=$profile[$field]; $filled++; }
            }
            if ($member->getDirtyAttributes() && !$member->save(false,array_keys($member->getDirtyAttributes()))) { return 1; }
        }
        $this->stdout("PASS team profiles: $filled empty fields filled.\n");
        return 0;
    }
    public function actionAdmin(): int
    {
        $username=(string)env('ADMIN_USERNAME','admin');
        if (User::find()->where(['username'=>$username])->exists()) { $this->stdout("Administrator already exists; password unchanged.\n"); return 0; }
        $password=(string)env('ADMIN_PASSWORD','');
        if (strlen($password)<12) { $this->stderr("Set ADMIN_PASSWORD (at least 12 characters), then run php yii app/admin.\n"); return 1; }
        Yii::$app->db->transaction(function () use ($username,$password) {
            $user=new User(['username'=>$username,'email'=>env('ADMIN_EMAIL','admin@example.com'),'display_name'=>'管理员']);
            $user->password_hash=password_hash($password,PASSWORD_DEFAULT);
            if (!$user->save()) { throw new \RuntimeException(json_encode($user->errors,JSON_UNESCAPED_UNICODE)); }
            $role=Role::findOne(['name'=>'admin']); Yii::$app->db->createCommand()->insert('user_roles',['user_id'=>$user->id,'role_id'=>$role->id])->execute();
        });
        $this->stdout("Administrator created.\n"); return 0;
    }
    /** @var bool generate a random password instead of reading one from the terminal or STDIN */
    public $generate=false;
    public function options($actionID): array { return $actionID==='reset-password'?['generate']:parent::options($actionID); }
    /**
     * Sets a new password for an existing account: php yii app/reset-password admin [--generate].
     * The password is read without echo (or from piped STDIN), never from argv; rotating auth_key ends every
     * existing session and remember-me cookie of that account.
     */
    public function actionResetPassword(string $username): int
    {
        $user=User::findOne(['username'=>$username]);
        if(!$user) { $this->stderr("No account named '$username'.\n"); return 1; }
        $password=$this->generate?Yii::$app->security->generateRandomString(20):$this->readSecret('New password: ');
        if(!$this->generate && stream_isatty(STDIN) && $this->readSecret('Repeat password: ')!==$password) { $this->stderr("Passwords do not match; nothing changed.\n"); return 1; }
        if(strlen($password)<12 || strlen($password)>128) { $this->stderr("Password must be 12-128 characters; nothing changed.\n"); return 1; }
        $user->password_hash=password_hash($password,PASSWORD_DEFAULT); $user->auth_key=Yii::$app->security->generateRandomString(48);
        $user->save(false,['password_hash','auth_key']);
        \app\services\AuditService::record('password_reset','users',(int)$user->id,['via'=>'console']);
        $this->stdout("Password reset for '$username'".($user->isAdmin()?' (administrator)':'')."; existing sessions were signed out.\n");
        if($this->generate) { $this->stdout("New password (shown once): $password\n"); }
        return 0;
    }
    private function readSecret(string $label): string
    {
        $tty=stream_isatty(STDIN); $hide=$tty && DIRECTORY_SEPARATOR==='/';
        if($tty) { $this->stdout($label); } if($hide) { shell_exec('stty -echo'); }
        $value=rtrim((string)fgets(STDIN),"\r\n");
        if($hide) { shell_exec('stty echo'); $this->stdout("\n"); }
        return $value;
    }
    public function actionAudit(): int
    {
        $counts=[]; foreach (Yii::$app->db->schema->getTableNames() as $table) { $counts[$table]=(int)(new \yii\db\Query())->from($table)->count('*',Yii::$app->db); }
        $coverage=[]; foreach (['players'=>'photo_url','teams'=>'flag_url','team_members'=>'photo_url'] as $table=>$field) { $coverage[$table]=['total'=>$counts[$table]??0,'nonempty'=>(int)(new \yii\db\Query())->from($table)->where(['not',[$field=>null]])->andWhere(['<>',$field,''])->count()]; }
        $this->stdout(json_encode(['tables'=>$counts,'media_field_coverage'=>$coverage,'note'=>'URL nonempty counts do not establish accessibility or licence.'],JSON_PRETTY_PRINT|JSON_UNESCAPED_UNICODE)."\n"); return 0;
    }
    public function actionWelcome(): int
    {
        $result=(new \app\services\CommunitySeedService())->purgeDemoFixtures();
        $this->stdout('Generated community fixtures removed '.json_encode($result,JSON_UNESCAPED_UNICODE)."\n");
        return 0;
    }
    public function actionDictionary(): int
    {
        $text="# WorldCup Universe V2｜数据库字典\n\n从本次迁移后的实际 MySQL schema 导出。空白来源不推断为已核验。\n\n";
        foreach(Yii::$app->db->schema->getTableNames() as $name) {
            $table=Yii::$app->db->schema->getTableSchema($name);
            $text.="## `{$name}`\n\n主键：`".implode('`,`',$table->primaryKey)."`。\n\n字段 | 类型 | 可空 | 默认值 | 注释\n---|---|---|---|---\n";
            foreach($table->columns as $col) { $default=$col->defaultValue===null?'NULL':(string)$col->defaultValue; $text.='`'.$col->name.'` | `'.$col->dbType.'` | '.($col->allowNull?'是':'否').' | '.str_replace('|','\\|',$default).' | '.str_replace('|','\\|',$col->comment?:'—')."\n"; }
            foreach($table->foreignKeys as $fk) { $target=array_shift($fk); $text.="\n外键：`".implode('`,`',array_keys($fk))."` → `{$target}` (`".implode('`,`',array_values($fk))."`)。\n"; }
            $text.="\n";
        }
        file_put_contents(Yii::getAlias('@app/storage/generated/database-dictionary.md'),$text); $this->stdout("Database dictionary generated.\n"); return 0;
    }
}
