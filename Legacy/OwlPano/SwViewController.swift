//
//  SwViewController.swift
//  CVOpenStitch
//
//  Created by Foundry on 04/06/2014.
//  Copyright (c) 2014 Foundry. All rights reserved.
//

import UIKit
import MobileCoreServices
import PhotosUI
import SwiftyGif
import os
import ImageIO
class SharedImages {
    var images: [UIImage] = []
    var times: [NSNumber] = []
}
class SwViewController: UIViewController, UIScrollViewDelegate {
    
    @IBOutlet weak var cropBtn: UIButton!
    @IBOutlet weak var loadingView: UIImageView!
    @IBOutlet var spinner:UIActivityIndicatorView!
    @IBOutlet var imageView:UIImageView?
    @IBOutlet var scrollView:UIScrollView!
    var panorama: Bool = true;
    var cropped: Bool = false;
    var stitchedImage: UIImage?;
    var croppedImage: UIImage?;
    var sharedImages = SharedImages();
    var workItem: DispatchWorkItem?;
    
    func getMemory() -> Int {
        let size = os_proc_available_memory()
        return Int(size);
    }
    
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        // Custom initialization
    }
    
    required init?(coder aDecoder: NSCoder)
    {
        super.init(coder: aDecoder)
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        self.scrollView.delegate = self;
        do {
            let gif = try UIImage(gifName: "owl-simple.gif")
            self.loadingView.setGifImage(gif, loopCount: -1)
        } catch {
            print(error)
        }
        // Do any additional setup after loading the view.
    }
    
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if(self.workItem != nil) {
            
            DispatchQueue.main.async {
                self.loadingView.isHidden = true;
                self.spinner.stopAnimating()
//                let alert = UIAlertController(title: "Pano Owl cannot stitch your selected images. Please try again with a different selection. This app requires each section of the panorama to have at least a 33% overlap from one image to the next. Also please shoot your panaorama frames in a grid fashion where you move from right to left for each row top to bottom of your panorama.", message: nil, preferredStyle: .alert)
//                alert.addAction(UIAlertAction(title: "Ok", style: .default, handler: nil))
//                self.present(alert, animated: true)
            }
            
            //self.workItem?.cancel()
            //self.workItem = nil;
        }
        // Dispose of any resources that can be recreated.
    }
    
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        
        self.imageView?.image = nil;
        
        let refreshAlert = UIAlertController(title: "Welcome", message: "Please select the photos you wish to stitch", preferredStyle: UIAlertController.Style.alert)

        refreshAlert.addAction(UIAlertAction(title: "Select Photos", style: .default, handler: { (action: UIAlertAction!) in
            self.openPhotoBrowser()
              print("Select Photos")
        }))

        refreshAlert.addAction(UIAlertAction(title: "Cancel", style: .cancel, handler: { (action: UIAlertAction!) in
              print("Cancel")
        }))
        
        present(refreshAlert, animated: true, completion: nil)
    }
    
    @IBAction func toggleCrop(_ sender: Any) {
        
        guard self.imageView != nil else {
            return;
        }
        guard stitchedImage != nil else {
            return;
        }
        
        if (self.cropped) {
            self.imageView?.image = self.stitchedImage;
            self.cropped = false;
        } else {
            self.imageView?.image = self.croppedImage ?? (CVWrapper.crop(self.stitchedImage!, andResult: &self.croppedImage) ? self.croppedImage : nil);
            
            self.croppedImage = self.imageView?.image
            self.cropped = true;
        }
        
        self.cropBtn.setTitle((self.cropped) ? ((self.panorama) ? "Uncrop" : "Normalize") : ((self.panorama) ? "Crop" : "Undo"), for: .normal);
        
    }

    func stitched(images: [UIImage]) async throws -> UIImage {
        let stitchedImage:UIImage = try CVWrapper.process(images)
        return stitchedImage
    }
    
    func hdr(images: [UIImage]) async -> UIImage {
        let hdrImage:UIImage = CVWrapper.hdr(images, times: self.sharedImages.times)!;
        return hdrImage
    }
    
    @IBAction func saveImage(_ sender: Any) {
        if let image = self.imageView?.image {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
            let refreshAlert = UIAlertController(title: "Saved", message: "The panorama was saved to your Photos Library", preferredStyle: UIAlertController.Style.alert)

            refreshAlert.addAction(UIAlertAction(title: "Ok", style: .default, handler: { (action: UIAlertAction!) in
                //self.openPhotoBrowser()
            }))
            
            present(refreshAlert, animated: true, completion: nil)
            
            //self.imageView?.image = nil;
        }
    }
    
    @IBAction func selectPhotos(_ sender: Any) {
        openPhotoBrowser()
    }
    
    func openPhotoBrowser() {
        
        PHPhotoLibrary.requestAuthorization { (status) in
            if status == .authorized || status == .limited {
                print("Permission granted")
                    
                    var configuration = PHPickerConfiguration()
                    configuration.filter = .images
                configuration.selectionLimit = 0
                configuration.preferredAssetRepresentationMode = .current

                DispatchQueue.main.async {
                    let picker = PHPickerViewController(configuration: configuration)
                    picker.delegate = self
                    self.present(picker, animated: true, completion: nil)
                }
            } else {
                
            DispatchQueue.main.async {
                let refreshAlert = UIAlertController(title: "Warning", message: "To use this app you must allow Photo Library access. If you already denied access please find the app under the Settings app and grant permissions to this app.", preferredStyle: UIAlertController.Style.alert)

                refreshAlert.addAction(UIAlertAction(title: "Ok", style: .default, handler: { (action: UIAlertAction!) in
                    self.openPhotoBrowser()
                }))
                self.present(refreshAlert, animated: true, completion: nil)
            }
                print("Blocked");
            }
        }
        
        
        
    }
    
    @IBOutlet weak var saveImageBtn: UIButton!
    
    func stitch() {
        self.stitchedImage = nil;
        self.croppedImage = nil;
        
        DispatchQueue.main.async {
            
            self.saveImageBtn.isEnabled = false;
            self.loadingView.isHidden = false;
            //self.spinner.startAnimating()
        }
        
        self.workItem = DispatchWorkItem {


            Task {
                do {
                    let image: UIImage = try await self.stitched(images: self.sharedImages.images)
                    self.stitchedImage = image;
                    
                    NSLog("Cropping...")
                    var croppedImage: UIImage? = nil;
                    if(CVWrapper.crop(image, andResult: &croppedImage)) {
                        self.croppedImage = croppedImage
                        self.cropped = true;
                    } else {
                        
                        croppedImage = image.cropAlpha();
                        
                        self.croppedImage = croppedImage
                        
                        self.cropped = true;
                    }
                    
                                
                    DispatchQueue.main.async {
                        
                        self.cropBtn.setTitle("Uncrop", for: .normal)

                        let imageView:UIImageView = UIImageView.init(image: self.croppedImage)
                        self.imageView = imageView
                        self.scrollView.addSubview(self.imageView!)
        //                self.scrollView.backgroundColor = UIColor.black
                        self.scrollView.contentSize = self.imageView!.bounds.size
        //
                        let normalScale = self.scrollView.bounds.width / imageView.bounds.width
                        self.scrollView.zoomScale = normalScale
                        self.scrollView.minimumZoomScale = normalScale * 1 // or, if you want to allow the image to be made smaller, '* 0.5' or '* 0.25' or something
                        self.scrollView.maximumZoomScale = normalScale * 6
                        self.scrollView.delegate = self
        //                self.scrollView.contentOffset = CGPoint(x: -(self.scrollView.bounds.size.width - self.imageView!.bounds.size.width)/2.0, y: -(self.scrollView.bounds.size.height - self.imageView!.bounds.size.height)/2.0)
        //                NSLog("scrollview \(self.scrollView.contentSize)")
                        self.scrollView.setZoomScale(normalScale * 1, animated: true)
                        self.loadingView.isHidden = true;
                        self.spinner.stopAnimating()
                        self.saveImageBtn.isEnabled = true;
                    }
                } catch let error as NSError {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(3_000)) {
                        let alert = UIAlertController(title: "Pano Owl cannot stitch your selected images. ", message: error.localizedDescription, preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
                        self.show(alert, sender: nil)
                        self.loadingView.isHidden = true;
                        self.spinner.stopAnimating()
                        self.saveImageBtn.isEnabled = true;
                    }
                }
            }
        }
        guard let task = workItem else {
            return;
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_000), execute: task)

    }
    
    func imageIsNil(image : UIImage)-> Bool
    {

       if (image.size.width != 0)
        {
            return false
        }
        else
        {
            return true
        }
    }
    
    func merge() {
        self.stitchedImage = nil;
        self.croppedImage = nil;
        
        DispatchQueue.main.async {
            
            self.saveImageBtn.isEnabled = false;
            self.loadingView.isHidden = false;
            //self.spinner.startAnimating()
        }
        
        self.workItem = DispatchWorkItem {


            Task {
                let image: UIImage = await self.hdr(images: self.sharedImages.images)
                
                self.stitchedImage = image;
                self.croppedImage = self.getImageFromDir("ldr-Drago.png") ?? image;
                            
                let fileManager = FileManager.default
                let myDocuments = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
                let cleanPath = myDocuments.appendingPathComponent("ldr-Drago.png")
                
                try? fileManager.removeItem(at: cleanPath);
                
                
                        
                
                DispatchQueue.main.async {
                    if(self.imageIsNil(image: image)) {
                        let alert = UIAlertController(title: "Unable to complete HDR Merge, Please ensure you selected images with minimal shake between shots, a Tripod is very helpful. Also ensure you change the exposure time between shots and keep all other settings constant such as ISO, Aperature and White Balance. Ensure focus does not change drastically between shots.", message: nil, preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil));

                        self.present(alert, animated: true)
                        
                        self.loadingView.isHidden = true;
                        self.spinner.stopAnimating()
                        self.saveImageBtn.isEnabled = true;
                        
                        self.stitchedImage = nil;
                        self.croppedImage = nil;
                            
                    }
                    
                    self.cropBtn.setTitle("Normalize", for: .normal)

                    let imageView:UIImageView = UIImageView.init(image: self.croppedImage)
                    self.imageView = imageView
                    self.scrollView.addSubview(self.imageView!)
    //                self.scrollView.backgroundColor = UIColor.black
                    self.scrollView.contentSize = self.imageView!.bounds.size
    //
                    let normalScale = self.scrollView.bounds.width / imageView.bounds.width
                    self.scrollView.zoomScale = normalScale
                    self.scrollView.minimumZoomScale = normalScale * 1 // or, if you want to allow the image to be made smaller, '* 0.5' or '* 0.25' or something
                    self.scrollView.maximumZoomScale = normalScale * 6
                    self.scrollView.delegate = self
    //                self.scrollView.contentOffset = CGPoint(x: -(self.scrollView.bounds.size.width - self.imageView!.bounds.size.width)/2.0, y: -(self.scrollView.bounds.size.height - self.imageView!.bounds.size.height)/2.0)
    //                NSLog("scrollview \(self.scrollView.contentSize)")
                    self.scrollView.setZoomScale(normalScale * 1, animated: true)
                    self.loadingView.isHidden = true;
                    self.spinner.stopAnimating()
                    self.saveImageBtn.isEnabled = true;
                }
            }
        }
        guard let task = workItem else {
            return;
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_000), execute: task)

    }
    
    public func getImageFromDir(_ imageName: String) -> UIImage? {

        if let documentsUrl = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let fileURL = documentsUrl.appendingPathComponent(imageName)
            do {
                let imageData = try Data(contentsOf: fileURL)
                return UIImage(data: imageData)
            } catch {
                print("Not able to load image")
            }
        }
        return nil
    }
    
    public func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerScrollViewContents()
    }

    private var scrollViewVisibleSize: CGSize {
        let contentInset = scrollView.contentInset
        let scrollViewSize = scrollView.bounds.standardized.size
        let width = scrollViewSize.width - contentInset.left - contentInset.right
        let height = scrollViewSize.height - contentInset.top - contentInset.bottom
        return CGSize(width:width, height:height)
    }

    private var scrollViewCenter: CGPoint {
        let scrollViewSize = self.scrollViewVisibleSize
        return CGPoint(x: scrollViewSize.width / 2.0,
                       y: scrollViewSize.height / 2.0)
    }

    private func centerScrollViewContents() {
        guard let image = imageView?.image else {
            return
        }

        let imgViewSize = imageView?.frame.size
        let imageSize = image.size

        var realImgSize: CGSize
        if imageSize.width / imageSize.height > imgViewSize!.width / imgViewSize!.height {
            realImgSize = CGSize(width: imgViewSize!.width,height: imgViewSize!.width / imageSize.width * imageSize.height)
        } else {
            realImgSize = CGSize(width: imgViewSize!.height / imageSize.height * imageSize.width, height: imgViewSize!.height)
        }

        var frame = CGRect.zero
        frame.size = realImgSize
        imageView?.frame = frame

        let screenSize  = scrollView.frame.size
        let offx = screenSize.width > realImgSize.width ? (screenSize.width - realImgSize.width) / 2 : 0
        let offy = screenSize.height > realImgSize.height ? (screenSize.height - realImgSize.height) / 2 : 0
        scrollView.contentInset = UIEdgeInsets(top: offy,
                                               left: offx,
                                               bottom: offy,
                                               right: offx)

        // The scroll view has zoomed, so you need to re-center the contents
        let scrollViewSize = scrollViewVisibleSize

        // First assume that image center coincides with the contents box center.
        // This is correct when the image is bigger than scrollView due to zoom
        var imageCenter = CGPoint(x: scrollView.contentSize.width / 2.0,
                                  y: scrollView.contentSize.height / 2.0)

        let center = scrollViewCenter

        //if image is smaller than the scrollView visible size - fix the image center accordingly
        if scrollView.contentSize.width < scrollViewSize.width {
            imageCenter.x = center.x
        }

        if scrollView.contentSize.height < scrollViewSize.height {
            imageCenter.y = center.y
        }

        imageView?.center = imageCenter
    }
    
    func viewForZooming(in scrollView:UIScrollView) -> UIView? {
        return self.imageView!
    }
    
    func safeResizeImage( image: UIImage, count: Int) -> UIImage? {
        let dem = 4;
        let num = 3;
        let RamSafe = Double((self.getMemory() / dem ) * num);
        print("ram", RamSafe)
        print("sizeInBytes", image.sizeInBytes)
        print("count", count)
        print("full_size", Double(image.sizeInBytes * count));
              let fullSize: Double = Double(image.sizeInBytes * count);
        var ratio: Double = 1.0
        
        if(fullSize > RamSafe) {
            ratio = RamSafe / fullSize;
        }
        
        if(ratio > 1.0) {
            ratio = 1.0
        }
        
        print("ratio", ratio);
        var max_width = Double(image.size.width) * ratio;
            max_width.round(.down);
        let safeWidth = (RamSafe / (1024*1024)) * 1.15;
        print("safe_width: ", safeWidth);
        if (max_width > safeWidth) {
            max_width = safeWidth;
        }
        print("max_width", max_width);
        return image.resizeImage(newWidth: CGFloat(max_width))
    }
    
    func makeImagesSameSize(sharedImages: SharedImages) {
        var minSize: CGSize?
        for image in sharedImages.images {
            if let min = minSize {
                if image.size.width < min.width {
                    minSize = image.size
                }
            } else {
                minSize = image.size
            }
        }
        
        for (index, image) in sharedImages.images.enumerated() {
            sharedImages.images[index] = image.resizeImage(size: (minSize ?? sharedImages.images.first?.size) ?? image.size) ?? sharedImages.images[index]
        }
    }
    
    func managePHPickerResult(results : [PHPickerResult]) {
        
            DispatchQueue.main.async {
                self.imageView?.image = nil;
                self.saveImageBtn.isEnabled = false;
                self.loadingView.isHidden = false;
                //self.spinner.startAnimating()
            }
        self.sharedImages.images = [];
        let group = DispatchGroup()
        var failure = false;
        var first = true;
        results.forEach({ result in
            group.enter()
            result.itemProvider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { (url, error) in
                defer {
                    group.leave()
                }
                
                guard let url = url, error == nil, let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                    return
                }
                
                if first {
                    guard let newShrunkImage = self.safeResizeImage(image: image, count: results.count) else {
                        return
                    }
                    self.sharedImages.images.append(newShrunkImage)
                    first = false
                } else {
                    if let firstImage = self.sharedImages.images.first {
                        guard let newShrunkImage = image.resizeImage(size: firstImage.size) else {
                            return;
                        }
                        
                        self.sharedImages.images.append(newShrunkImage)
                    }
                }
                
                if let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil)
                    var success = false;
                    if let dict = imageProperties as? [String: Any] {
                        if let exifData = dict["{Exif}"] as? [String: Any] {
                            if let exposureTime = exifData["ExposureTime"] as? NSNumber {
                                //print(exposureTime)
                                self.sharedImages.times.append(exposureTime)
                                success = true;
                            }
                        }
                    }
                    if( !success ) {
                        failure = true;
                        return;
                    }
                }
            }
        })
        
        
        group.notify(queue: .main) {
            
            self.makeImagesSameSize(sharedImages: self.sharedImages);
            print(self.sharedImages.images.count);
            let alert = UIAlertController(title: "Select Merge Operation?", message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Panorama", style: .default, handler: { action in
                self.panorama = true;
                self.stitch();
            }))


            alert.addAction(UIAlertAction(title: "HDR", style: .default, handler: { action in
                self.panorama = false;
                print(self.sharedImages.times.count)
                print(self.sharedImages.images.count)
                if(failure) {
                    let alert = UIAlertController(title: "Incompatible Selection: Cannot Read Exposure Time of at least one of the selected images.", message: nil, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))

                    self.present(alert, animated: true);
                    
                    self.saveImageBtn.isEnabled = false;
                    self.loadingView.isHidden = true;
                    return;
                }
                var lastSize: CGSize = self.sharedImages.images[0].size
                for image in self.sharedImages.images {
                    if image.size != lastSize {
                        print(lastSize)
                        print(image.size)
                        let alert = UIAlertController(title: "Incompatible Selection: Selected Images are not all the same size.", message: nil, preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))

                        self.present(alert, animated: true);
                        
                        self.saveImageBtn.isEnabled = false;
                        self.loadingView.isHidden = true;
                        return;
                    }
                    lastSize = image.size
                }
                self.merge();
            }))

            self.present(alert, animated: true)
        }
                       
       
//        // unpack the selected items
//        for result in results {
//            result.itemProvider.loadObject(ofClass: UIImage.self) { reading, error in
//                processed += 1;
//                guard let image = reading as? UIImage, error == nil else{
//                    print(error?.localizedDescription)
//                    return
//                }
//                images.append(self.resizeImage(image: image, newWidth: CGFloat(max_image_width)))
//                if processed >= results.count {
//
//                  print(images);
//                    self.stitch(imageArray: images);
//                }
//            }
//
//
//          }
        
    }
            
}

// MARK: PHPickerViewControllerDelegate Methods
extension SwViewController: PHPickerViewControllerDelegate {

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        // Always dismiss the picker first
        dismiss(animated: true)
        if !results.isEmpty { managePHPickerResult(results: results) }
    }

}

extension UIImage {
    func resizeImage(newWidth: CGFloat) -> UIImage? {
        
        let image = self;
        
        if newWidth >= image.size.width {
            return image
        }
       let scale = newWidth / image.size.width
        var newHeight = image.size.height * scale
        newHeight.round(.down)
        
       UIGraphicsBeginImageContext(CGSize(width: newWidth, height: newHeight))
        image.draw(in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
       let newImage = UIGraphicsGetImageFromCurrentImageContext()
       UIGraphicsEndImageContext()

       return newImage
   }
    
    func resizeImage(size: CGSize) -> UIImage? {
        
        let image = self;
       UIGraphicsBeginImageContext(size)
        image.draw(in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
       let newImage = UIGraphicsGetImageFromCurrentImageContext()
       UIGraphicsEndImageContext()

       return newImage
   }
    
    
    func remove(color: UIColor) -> UIImage? {
        
        let cgColor = color.cgColor
        let components = cgColor.components
        var r = components?[0] ?? 0.0
        var g = components?[1] ?? 0.0
        var b = components?[2] ?? 0.0
        
        r = r * 255.0
        g = g * 255.0
        b = b * 255.0
        
        let colorMasking: [CGFloat] = [r, r, g, g, b, b]
        
        let image = UIImage(data: self.jpegData(compressionQuality: 1.0)!)!
        let rawImageRef: CGImage = image.cgImage!
        
        UIGraphicsBeginImageContext(image.size);
        
        let maskedImageRef = rawImageRef.copy(maskingColorComponents: colorMasking)
        UIGraphicsGetCurrentContext()?.translateBy(x: 0.0,y: image.size.height)
        UIGraphicsGetCurrentContext()?.scaleBy(x: 1.0, y: -1.0)
        UIGraphicsGetCurrentContext()?.draw(maskedImageRef!, in: CGRect.init(x: 0, y: 0, width: image.size.width, height: image.size.height))
        let result = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        
        return result
    }
    
    func cropAlpha() -> UIImage {
        
        // return self;
        
        //scale down a lot to make the algorithm more accurate.
        guard let cgImage = self.resizeImage(newWidth: 260)?.cgImage else {
            return self
        }
        
        let width = cgImage.width
        let height = cgImage.height
        
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerPixel:Int = 4
        let bytesPerRow = bytesPerPixel * width
        let bitsPerComponent = 8
        let bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo),
            let ptr = context.data?.assumingMemoryBound(to: UInt8.self) else {
                return self
        }
        
        context.draw(self.cgImage!, in: CGRect(x: 0, y: 0, width: width, height: height))
        
        let hbailPercentage: Double = 0.15;
        let vbailPercentage: Double = 0.01;
        var leftEdge: Int = 0;
        var rightEdge: Int = width;
        var topEdge: Int = 0;
        var bottomEdge: Int = width;
        
        var lc: Int = 0;
        var rc: Int = 0;
        var tc: Int = 0;
        var bc: Int = 0;
        var mlc: Int = 0;
        var mrc: Int = 0;
        var mtc: Int = 0;
        var mbc: Int = 0;
        
        var failureCount: Int = 0;
        // scanning vertically left to right
        outerLoop: for x in 1 ..< width {
            lc = 0;
            for y in 1 ..< height {
                
                let i = bytesPerRow * Int(y) + bytesPerPixel * Int(x)
                
                let r = CGFloat(ptr[i]) / 255.0
                let g = CGFloat(ptr[i + 1]) / 255.0
                let b = CGFloat(ptr[i + 2]) / 255.0
                // let a = CGFloat(ptr[i + 3]) / 255.0
                
                if (r > 0 && g > 0 && b > 0) {
                    // Opaque non black color
                    if x < width / 2 {
                        lc += 1;
                    }
                }
//                if(a>0) {
//                    // non Alpha Color
//                    if x < width / 2 {
//                        lc += 1;
//                    }
//                }
            }
            
            if x < width / 2 {
                if (lc > mlc) {
                    mlc = lc;
                    leftEdge = x;
                } else if failureCount > Int(Double(mlc) * hbailPercentage) {
                    break outerLoop;
                } else {
                    failureCount += 1;
                }
            }
        }
        
        failureCount = 0;
        
        print("Found Left Edge", leftEdge);
        
        // scanning vertically left to right
        outerLoop: for x in (Int(width / 2) ..< width).reversed()  {
            rc = 0;
            for y in 1 ..< height {
                
                let i = bytesPerRow * Int(y) + bytesPerPixel * Int(x)
                
                let r = CGFloat(ptr[i]) / 255.0
                let g = CGFloat(ptr[i + 1]) / 255.0
                let b = CGFloat(ptr[i + 2]) / 255.0
                // let a = CGFloat(ptr[i + 3]) / 255.0
                
                if (r > 0 && g > 0 && b > 0) {
                    // Opaque non black color
                    if x > width / 2 {
                        rc += 1;
                    }
                }
//                if(a>0) {
//                    // non Alpha Color
//                    if x > width / 2 {
//                        rc += 1;
//                    } else {
//                        lc += 1;
//                    }
//                }
            }
            
            if x > width / 2 {
                if (rc >  mrc) {
                    mrc = rc;
                    rightEdge = x;
                } else if failureCount > Int(Double(mrc) * hbailPercentage) {
                    break outerLoop;
                } else {
                    failureCount += 1;
                }
            }
        }
        
        failureCount = 0;
        
        print("Found Right Edge", rightEdge);
        // scanning horizontally top to bottom
        outerLoop: for y in 1 ..< Int(height / 2) {
            tc = 0;
            for x in 1 ..< width {
                
                let i = bytesPerRow * Int(y) + bytesPerPixel * Int(x)
                
                let r = CGFloat(ptr[i]) / 255.0
                let g = CGFloat(ptr[i + 1]) / 255.0
                let b = CGFloat(ptr[i + 2]) / 255.0
                // let a = CGFloat(ptr[i + 3]) / 255.0
                
                if (r > 0 && g > 0 && b > 0) {
                    
                    // Opaque non black color
                    if y < height / 2 {
                        tc += 1;
                    }
                }
//                if(a>0) {
//                    // Non Alpha Color
//                    if y > height / 2 {
//                        bc += 1;
//                    } else {
//                        tc += 1;
//                    }
//                }
            }
            
            if y < height / 2 {
                if (tc >  mtc) {
                    mtc = tc;
                    topEdge = y;
                } else if failureCount > Int(Double(mtc) * vbailPercentage) {
                    break outerLoop;
                } else {
                    failureCount += 1;
                }
            } else {
                break outerLoop;
            }
        }
        
        failureCount = 0;
        print("Found Top Edge", topEdge);
        
        // scanning horizontally top to bottom
        outerLoop: for y in (Int(height / 2) ..< height).reversed()  {
            bc = 0;
            for x in 1 ..< width {
                
                let i = bytesPerRow * Int(y) + bytesPerPixel * Int(x)
                
                let r = CGFloat(ptr[i]) / 255.0
                let g = CGFloat(ptr[i + 1]) / 255.0
                let b = CGFloat(ptr[i + 2]) / 255.0
                // let a = CGFloat(ptr[i + 3]) / 255.0
                
                if (r > 0 && g > 0 && b > 0) {
                    
                    // Opaque non black color
                    if y > height / 2 {
                        bc += 1;
                    }
                }
//                if(a>0) {
//                    // Non Alpha Color
//                    if y > height / 2 {
//                        bc += 1;
//                    } else {
//                        tc += 1;
//                    }
//                }
            }
            
            if y > height / 2 {
                if (bc >  mbc) {
                    mbc = bc;
                    bottomEdge = y;
                } else if failureCount > Int(Double(mbc) * vbailPercentage) {
                    break outerLoop;
                } else {
                    failureCount += 1;
                }
            } else {
                break outerLoop;
            }
        }
        
        failureCount = 0;
        print("Found Bottom Edge", bottomEdge);
        
        let scale = self.size.width / CGFloat(cgImage.width)
        let scaleRectUp = CGRect(x: CGFloat(leftEdge) * scale, y: CGFloat(topEdge) * scale, width: CGFloat(rightEdge-leftEdge) * scale, height: CGFloat(bottomEdge-topEdge) * scale)
        print(scaleRectUp)
        print(width, "X", height)
        
        let imageScale:CGFloat = self.scale
        let croppedImage =  self.cgImage!.cropping(to: scaleRectUp)!
        let ret = UIImage(cgImage: croppedImage, scale: imageScale, orientation: self.imageOrientation)
        
        return ret;
    }
    
}

extension UIImage {
    var sizeInBytes: Int {
        guard let cgImage = self.cgImage else {
            // This won't work for CIImage-based UIImages
            assertionFailure()
            return 0
        }
        return Int(cgImage.bytesPerRow * cgImage.height)
    }
    func getJPEGSize() -> Int {
        return Int(self.jpegData(compressionQuality: 1)?.count ?? 0)
    }
    func getPNGSize() -> Int {
        return Int(self.pngData()?.count ?? 0)
    }
    func getBiggestSize() -> Int {
        let jpeg = self.getJPEGSize()
        let png = self.getPNGSize()
        let size = self.sizeInBytes
        print("jpeg: ", jpeg);
        print("png: ", png);
        print("size: ", size);
        return [self.getJPEGSize(), self.getPNGSize(), self.sizeInBytes].max() ?? self.sizeInBytes
    }
}

extension UIImage {
    func getExifData() -> CFDictionary? {
        var exifData: CFDictionary? = nil
        if let data = self.jpegData(compressionQuality: 1.0) {
            data.withUnsafeBytes {
                let bytes = $0.baseAddress?.assumingMemoryBound(to: UInt8.self)
                if let cfData = CFDataCreate(kCFAllocatorDefault, bytes, data.count),
                    let source = CGImageSourceCreateWithData(cfData, nil) {
                    exifData = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                }
            }
        }
        return exifData
    }
}
