/////////////////////////
/*
 
 // stitching.cpp
 // adapted from stitching.cpp sample distributed with openCV source.
 // adapted by Foundry for iOS
 
 */




#include "stitching.h"
#include <iostream>
#include <fstream>

#include "opencv2/stitching.hpp"

#define ENABLE_LOG 1
#define LOG(msg) std::cout << msg
#define LOGLN(msg) std::cout << msg << std::endl

using namespace std;
using namespace cv;

bool try_use_gpu = false;
vector<Mat> imgs;
string result_name = "result.jpg";

void printUsage();
int parseCmdArgs(int argc, char** argv);

cv::Mat stitch (vector<Mat>& images)
{
    imgs = vector<Mat>();
    for( Mat img : images) {
        Rect rect(0, 0, img.cols / 2, img.rows);
        imgs.push_back(img(rect).clone());
        rect.x = img.cols / 3;
        imgs.push_back(img(rect).clone());
        rect.x = img.cols / 2;
        imgs.push_back(img(rect).clone());
        img.release();
        
    }
    LOGLN("Images Loaded");
    Mat pano;
    Ptr<Stitcher> stitcher = Stitcher::create();
    Stitcher::Status status = stitcher->stitch(imgs, pano);
    
    imgs = vector<Mat>();
    std::string errorString = "";
    switch (status) {
        case cv::Stitcher::OK:
            break;
        case cv::Stitcher::ERR_NEED_MORE_IMGS:
            errorString += "need more images meaning that there is either not enough overlap where one photo section overlaps another photo section by at least 30% to stitch your sources images or you need to supply more source images.";
            break;
        case cv::Stitcher::ERR_HOMOGRAPHY_EST_FAIL:
            errorString += "homography failed meaning that you did not capture the source images using only rotation and maintaining a minimum distance of at least 10ft from any foreground subject matter. ";
            break;
        case cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL:
            errorString += "camera params adjust failed meaning that some of the source images may have been captured with different settings than the rest of the source images. Make sure you are captuing every section of the panorama at the same focal length, iso, aperature, shutter speed and even white balance. Changes to these settings part way through capturing the panorama makes stitching more likely to fail.";
            break;
    }
    if (errorString.length() > 0 && pano.empty()) {
        throw invalid_argument(errorString);
    } else {
        return pano;
    }
}

