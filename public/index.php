<?php
/**
 * 文件作用：网站唯一入口：加载 Composer 与 Yii2，读取 config/web.php 并运行应用。
 */

declare(strict_types=1);

if (PHP_SAPI === 'cli-server') {
    // 解码 %E8… 这类编码，文件名含中文的静态文件（如 /release/ 下的提交包）也能直接下载
    $path = rawurldecode(parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH) ?: '/');
    $file = realpath(__DIR__ . $path);
    if ($path !== '/' && $file && is_file($file) && str_starts_with(str_replace('\\','/',$file),str_replace('\\','/',__DIR__).'/')) {
        return false;
    }
    // The PHP built-in server replaces SCRIPT_FILENAME with a dotted route such as
    // /downloads/team/file.pdf. Keep Yii's pretty-url request object anchored to
    // this front controller for local acceptance and upload tests.
    $_SERVER['SCRIPT_FILENAME']=__FILE__;
    $_SERVER['SCRIPT_NAME']='/index.php';
    $_SERVER['PHP_SELF']='/index.php';
}

$vendorAutoload = dirname(__DIR__) . '/vendor/autoload.php';
$yiiBootstrap = dirname(__DIR__) . '/vendor/yiisoft/yii2/Yii.php';
if (!is_file($vendorAutoload) || !is_file($yiiBootstrap)) {
    http_response_code(500);
    echo 'Yii2 vendor dependencies are missing. Run: D:\\XAMPP\\php\\php.exe -d extension=zip $env:TEMP\\composer.phar install';
    exit;
}

require $vendorAutoload;
require $yiiBootstrap;
require dirname(__DIR__) . '/app/bootstrap.php';
header('X-Backend: Yii2');

$config = require dirname(__DIR__) . '/config/web.php';
(new yii\web\Application($config))->run();
