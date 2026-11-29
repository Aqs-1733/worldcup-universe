<?php
/**
 * 文件作用：视图：赛事影像页（/watch）。本地影像在站内播放；央视网报道在央视网打开（央视网播放器不允许嵌入其他网站播放）。
 */
$this->title='赛事影像';
?>
<?= $this->render('_masthead',['heading'=>'赛事影像','photo'=>'metlife','photoLabel'=>'纽约／新泽西体育场','class'=>'watch-cover']) ?>
<header class="edition-page-intro"><div><h1>场边和看台的声音。</h1><p>本地影像直接在本站播放；央视网的 2026 世界杯报道受版权限制，点击后在央视网观看。</p></div></header>
<?php if($selected): ?>
  <?= $this->render('_video-shelf',['library'=>$library,'clip'=>$selected]) ?>
<?php else: ?>
  <section class="edition-video-empty"><span aria-hidden="true">▷</span><h2>影像正在整理</h2><p>当前没有可在本站直接播放的文件，可以在下方打开央视网的报道。</p></section>
<?php endif ?>
<?php /* 央视网报道：在新标签页打开央视网页面观看 */ ?>
<?php if($official): ?><section class="local-shelf-section"><h2>央视网报道</h2><nav class="cctv-video-list" aria-label="央视网报道"><?php foreach($official as $item): ?><a href="<?= e(safe_url($item['embed_url'])) ?>" target="_blank" rel="noopener"><span><?= e($item['provider']) ?> · <?= e($item['type']) ?></span><b><?= e($item['title']) ?></b><small><?= e($item['subtitle']) ?> · 在央视网观看 ↗</small></a><?php endforeach ?></nav></section><?php endif ?>
