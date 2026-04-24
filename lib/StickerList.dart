import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import 'StickerDetailPage.dart';
import 'data/Stickers.dart';
import 'data/Strings.dart';
import 'utils/SizeConfig.dart';

class StickerList extends StatefulWidget {
  @override
  _StickerListState createState() => _StickerListState();
}

class _StickerListState extends State<StickerList> {
  var data = Stickers.stickers_path;

  late BannerAd bannerAd1;
  bool isBannerAdLoaded = false;

  @override
  void initState() {
    super.initState();
    bannerAd1 = _getBannerAd();
  }

  BannerAd _getBannerAd() {
    return BannerAd(
      size: AdSize.largeBanner,
      adUnitId: Strings.iosAdmobBannerId,
      listener: BannerAdListener(
        onAdLoaded: (_) {
          setState(() {
            isBannerAdLoaded = true;
          });
        },
        onAdFailedToLoad: (ad, error) {
          isBannerAdLoaded = true;
          ad.dispose();
        },
      ),
      request: AdRequest(),
    )..load();
  }

  @override
  void dispose() {
    bannerAd1.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          "Stickers",
          style: Theme.of(context).appBarTheme.toolbarTextStyle,
        ),
      ),
      body: SafeArea(
        child: data != null
            ? GridView.builder(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2),
                itemCount: data.length,
                itemBuilder: (context, index) {
                  return GestureDetector(
                    onTap: () {
                      print("Click on Sticker Grid item $index");
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => StickerDetailPage(index),
                        ),
                      );
                    },
                    child: Padding(
                      padding:
                          EdgeInsets.all(1.93 * SizeConfig.widthMultiplier),
                      child: ListTile(
                        title: CachedNetworkImage(
                          imageUrl: data[index],
                          placeholder: (context, url) =>
                              const CircularProgressIndicator(
                            color: Colors.white,
                          ),
                          errorWidget: (context, url, error) =>
                              const Icon(Icons.error),
                          fadeOutDuration: const Duration(seconds: 1),
                          fadeInDuration: const Duration(seconds: 3),
                        ),
                      ),
                    ),
                  );
                },
              )
            : const Center(
                child: CircularProgressIndicator(),
              ),
      ),
      bottomNavigationBar: isBannerAdLoaded
          ? Container(
              alignment: Alignment.center,
              height: bannerAd1.size.height.toDouble(),
              width: bannerAd1.size.width.toDouble(),
              child: AdWidget(ad: bannerAd1),
            )
          : const SizedBox.shrink(),
    );
  }
}
