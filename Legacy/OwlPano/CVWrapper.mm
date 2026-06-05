//
//  CVWrapper.m
//  CVOpenTemplate
//
//  Created by Washe on 02/01/2013.
//  Copyright (c) 2013 foundry. All rights reserved.
//

#import "CVWrapper.h"
#import "UIImage+OpenCV.h"
#import "stitching.h"
#import "hdr.hpp"
#import "UIImage+Rotate.h"


#define CUTBLACKTHREASHOLD 0.05
@implementation CVWrapper

+ (nullable UIImage*) process:(NSArray<UIImage*>*)images error:(NSError**)error;
{
    if ([images count]==0){
        NSLog (@"imageArray is empty");
        return 0;
        }
    std::vector<cv::Mat> matImages;

    for (id image in images) {
        if ([image isKindOfClass: [UIImage class]]) {
            /*
             All images taken with the iPhone/iPa cameras are LANDSCAPE LEFT orientation. The  UIImage imageOrientation flag is an instruction to the OS to transform the image during display only. When we feed images into openCV, they need to be the actual orientation that we expect them to be for stitching. So we rotate the actual pixel matrix here if required.
             */
            UIImage* rotatedImage = [image rotateToImageOrientation];
            cv::Mat matImage = [rotatedImage CVMat3];
            NSLog (@"matImage: %@",image);
            matImages.push_back(matImage);
        }
    }
    NSLog (@"stitching...");
    cv::Mat stitchedMat;
    try {
        stitchedMat = stitch (matImages);
        NSLog(@"Made It!!!!");
        UIImage* result =  [UIImage imageWithCVMat:stitchedMat];
        return result;
    } catch (std::invalid_argument& e) {
        if (error) {
            std::string stdErrorMsg = e.what();
            NSString* errorMsg = [NSString stringWithUTF8String:stdErrorMsg.c_str()];
            NSDictionary* userInfo = @{
                NSLocalizedFailureReasonErrorKey : @"Stitching Error",
                NSLocalizedDescriptionKey : errorMsg
            };
            NSError* err = [NSError errorWithDomain:@"SwiftStitchErrorDomain" code:0 userInfo:userInfo];
            *error = err;
        }
        return nil;
    }
}

+ (nullable UIImage*) hdr:(NSArray<UIImage*>*)images times:(NSArray<NSNumber*>*)times;
{
    if ([images count]==0){
        NSLog (@"imageArray is empty");
        return 0;
    }
    std::vector<cv::Mat> matImages;
    std::vector<Float32> cpptimes;
    NSUInteger count = 0;
    for (id image in images) {
        if ([image isKindOfClass: [UIImage class]]) {
            /*
             All images taken with the iPhone/iPa cameras are LANDSCAPE LEFT orientation. The  UIImage imageOrientation flag is an instruction to the OS to transform the image during display only. When we feed images into openCV, they need to be the actual orientation that we expect them to be for stitching. So we rotate the actual pixel matrix here if required.
             */
            UIImage* rotatedImage = [image rotateToImageOrientation];
            cv::Mat matImage = [rotatedImage CVMat3];
            NSLog (@"matImage: %@",image);
            matImages.push_back(matImage);
            float time = [times[count] floatValue];
            NSLog (@"count: %lu",(unsigned long)count);
            
            NSLog (@"time: %f",time);
            cpptimes.push_back(time);
        }
        count++;
    }
    NSLog (@"hdr merging...");
    cv::Mat hdrMergedMat;
    try {
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, TRUE);
        NSString *documentsDirectory = [paths objectAtIndex:0];
        NSString *file = [documentsDirectory stringByAppendingPathComponent:@"ldr-Drago.png"];
        const char* filePath = [file UTF8String];
        hdrMergedMat = merge (matImages, cpptimes, std::string(filePath));
        NSLog(@"Made It!!!!");
        UIImage* result =  [UIImage imageWithCVMat:hdrMergedMat];
        return result;
    } catch (std::invalid_argument& e) {
        return nil;
    }
}

+ (bool) crop: (const UIImage*)image andResult: (UIImage**)result {
    
    UIImage* rotatedImage = [image rotateToImageOrientation];
    cv::Mat src = [rotatedImage CVMat3];
    cv::Mat dest;
    
    cv::Mat gray;
    
    if(src.empty()){
        return false;
    }
    
    cvtColor(src, gray, cv::COLOR_BGRA2GRAY);//convert src to gray

    cv::Rect roiRect(0,0,gray.cols,gray.rows); // start as the source image - ROI is the complete SRC-Image

    while (1) {
        NSLog(@"%d %d %d %d",roiRect.x,roiRect.y,roiRect.width,roiRect.height);

        bool isTopNotBlack=checkBlackRow(gray, roiRect.y,roiRect);
        bool isLeftNotBlack=checkBlackColumn(gray, roiRect.x,roiRect);
        bool isBottomNotBlack=checkBlackRow(gray, roiRect.y+(roiRect.height - 1),roiRect);
        bool isRightNotBlack=checkBlackColumn(gray, roiRect.x+roiRect.width,roiRect);

        if(isTopNotBlack && isLeftNotBlack && isBottomNotBlack && isRightNotBlack) {
            cv::Mat imageReference = src(roiRect);
            imageReference.copyTo(dest);
            
            *result = [UIImage imageWithCVMat:dest];
            return true;
        }
        // If not, scale ROI down
        // if x is increased, width has to be decreased to compensate
        if(!isLeftNotBlack) {
            roiRect.x++;
            roiRect.width--;
        }
        // same is valid for y
        if(!isTopNotBlack) {
            roiRect.y++;
            roiRect.height--;
        }
        if(!isRightNotBlack) {
            roiRect.width--;
        }
        if(!isBottomNotBlack) {
            roiRect.height--;
        }
        if(roiRect.width <= 0 || roiRect.height <= 0) {
            return false;
        }
    }
}

bool checkBlackRow(const cv::Mat& roi, int y, const cv::Rect &rect) {
    int zeroCount = 0;
    for(int x=rect.x; x<rect.width; x++) {
        if(roi.at<uchar>(y, x) == 0) {
            zeroCount++;
        }
    }
    if((zeroCount/(float)roi.cols)>CUTBLACKTHREASHOLD) {
        return false;
    }
    return true;
}


bool checkBlackColumn(const cv::Mat& roi, int x,const cv::Rect &rect) {
    int zeroCount = 0;
    for(int y=rect.y; y<rect.height; y++) {
        if(roi.at<uchar>(y, x) == 0) {
            zeroCount++;
        }
    }
    if((zeroCount/(float)roi.rows)>CUTBLACKTHREASHOLD) {
        return false;
    }
    return true;
}

@end
