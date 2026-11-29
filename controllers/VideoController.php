<?php
/**
 * 文件作用：比赛回放控制器：/watch 页面，嵌入央视网官方页面和本地视频。
 */
declare(strict_types=1);
namespace app\controllers;
use Yii;
final class VideoController extends BaseController
{
    public function actionIndex(?string $slug=null)
    {
        $official=is_file(ROOT_PATH.'/config/cctv-videos.php') ? require ROOT_PATH.'/config/cctv-videos.php' : [];
        $library=(new \app\services\LocalVideoLibrary())->all();
        $clipSlug=(string)Yii::$app->request->get('clip',$slug??'');
        // 旧链接 /watch?clip=<央视网条目>：央视网不允许在其他网站内播放，直接跳到央视网页面
        foreach ($official as $item) { if ($clipSlug!=='' && $item['slug']===$clipSlug) { return $this->redirect($item['embed_url']); } }
        // 站内只播放本地影像：指定了就播放指定的，否则播放第一段
        $selected=$clipSlug!=='' ? (new \app\services\LocalVideoLibrary())->find($clipSlug) : ($library[0] ?? null);
        if ($clipSlug!=='' && !$selected) { throw new \yii\web\NotFoundHttpException('影像不存在或尚未部署。'); }
        return $this->render('/catalog/videos',['official'=>$official,'library'=>$library,'selected'=>$selected]);
    }

    /** Streams a local shelf file with HTTP Range support for seeking. */
    public function actionStream(string $name)
    {
        $path=\app\services\LocalVideoLibrary::safeFile($name);
        if (!$path) { throw new \yii\web\NotFoundHttpException('视频文件不存在。'); }
        $mime=['mp4'=>'video/mp4','m4v'=>'video/mp4','webm'=>'video/webm'][strtolower(pathinfo($path,PATHINFO_EXTENSION))];
        Yii::$app->response->headers->set('Accept-Ranges','bytes')->set('Cache-Control','private, max-age=3600');
        return Yii::$app->response->sendFile($path,basename($path),['mimeType'=>$mime,'inline'=>true]);
    }
}
