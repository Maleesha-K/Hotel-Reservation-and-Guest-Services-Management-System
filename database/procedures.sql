USE hrgsms_db;
SHOW PROCEDURE STATUS WHERE Db = 'hrgsms_db';
SHOW CREATE PROCEDURE sp_CheckInGuest\G

-- ============================================
-- STORED PROCEDURES
-- ============================================

-- Procedure 1: Complete Check-In Process
DELIMITER //
CREATE PROCEDURE sp_CheckInGuest(
    IN p_bookingID BIGINT UNSIGNED
)
BEGIN
    DECLARE v_roomID BIGINT UNSIGNED;
    DECLARE v_current_status VARCHAR(20);
    
    -- Start transaction
    START TRANSACTION;
    
    -- Get booking details
    SELECT roomID, bookingStatus INTO v_roomID, v_current_status
    FROM Booking
    WHERE bookingID = p_bookingID;
    
    -- Validate booking status
    IF v_current_status != 'Booked' THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Booking must be in Booked status to check in';
    END IF;
    
    -- Update booking status
    UPDATE Booking
    SET bookingStatus = 'CheckedIn'
    WHERE bookingID = p_bookingID;
    
    -- Update room status (trigger will handle this, but explicit for clarity)
    UPDATE Room
    SET roomStatus = 'Occupied'
    WHERE roomID = v_roomID;
    
    COMMIT;
    
    SELECT 'Check-in successful' as Message;
END//
DELIMITER ;

-- Procedure 2: Complete Check-Out Process with Invoice Generation
DELIMITER //
CREATE PROCEDURE sp_CheckOutGuest(
    IN p_bookingID BIGINT UNSIGNED,
    OUT p_invoiceID BIGINT UNSIGNED,
    OUT p_totalAmount DECIMAL(15,2)
)
BEGIN
    DECLARE v_roomID BIGINT UNSIGNED;
    DECLARE v_branchID BIGINT UNSIGNED;
    DECLARE v_rate DECIMAL(10,2);
    DECLARE v_checkIn DATETIME;
    DECLARE v_checkOut DATETIME;
    DECLARE v_nights INT;
    DECLARE v_roomCharges DECIMAL(15,2);
    DECLARE v_serviceCharges DECIMAL(15,2);
    DECLARE v_taxAmount DECIMAL(10,2);
    DECLARE v_taxRate DECIMAL(5,4);
    DECLARE v_current_status VARCHAR(20);
    DECLARE v_invoice_exists INT;
    
    -- Start transaction
    START TRANSACTION;
    
    -- Get booking details
    SELECT roomID, branchID, rate, checkInDate, checkOutDate, bookingStatus
    INTO v_roomID, v_branchID, v_rate, v_checkIn, v_checkOut, v_current_status
    FROM Booking
    WHERE bookingID = p_bookingID;
    
    -- Validate booking status (must be CheckedIn to check out)
    IF v_current_status != 'CheckedIn' THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Cannot check out: booking is not CheckedIn';
    END IF;
    
    -- Calculate nights
    SET v_nights = DATEDIFF(v_checkOut, v_checkIn);
    IF v_nights < 1 THEN
        SET v_nights = 1;
    END IF;
    
    -- Calculate room charges
    SET v_roomCharges = v_rate * v_nights;
    
    -- Calculate service charges
    SELECT COALESCE(SUM(rate * quantity), 0) INTO v_serviceCharges
    FROM Service_Usage
    WHERE bookingID = p_bookingID;
    
    -- Get tax rate
    SELECT rate INTO v_taxRate
    FROM Tax_Policy
    WHERE appliesTo = 'Room'
    LIMIT 1;
    
    IF v_taxRate IS NULL THEN
        SET v_taxRate = 0.15; -- Default 15%
    END IF;
    
    -- Calculate tax
    SET v_taxAmount = (v_roomCharges + v_serviceCharges) * v_taxRate;
    
    -- Check if invoice exists
    SELECT COUNT(*) INTO v_invoice_exists
    FROM Invoice
    WHERE bookingID = p_bookingID;
    
    -- Create or update invoice
    IF v_invoice_exists = 0 THEN
        INSERT INTO Invoice (
            bookingID, policyID, paymentPlan,
            roomCharges, serviceCharges, taxAmount,
            discountAmount, settledAmount, invoiceStatus
        )
        SELECT 
            p_bookingID,
            (SELECT policyID FROM Tax_Policy WHERE appliesTo = 'Room' LIMIT 1),
            'Full',
            v_roomCharges,
            v_serviceCharges,
            v_taxAmount,
            0.00,
            0.00,
            'Pending';
        
        SET p_invoiceID = LAST_INSERT_ID();
    ELSE
        SELECT invoiceID INTO p_invoiceID
        FROM Invoice
        WHERE bookingID = p_bookingID;
    END IF;
    
    -- Update booking status
    UPDATE Booking
    SET bookingStatus = 'CheckedOut'
    WHERE bookingID = p_bookingID;
    
    -- Update room status (trigger will handle this)
    UPDATE Room
    SET roomStatus = 'Available'
    WHERE roomID = v_roomID;
    
    -- Calculate total amount
    SET p_totalAmount = v_roomCharges + v_serviceCharges + v_taxAmount;
    
    COMMIT;
END//
DELIMITER ;

-- Procedure 3: Process Payment
DELIMITER //
CREATE PROCEDURE sp_ProcessPayment(
    IN p_invoiceID BIGINT UNSIGNED,
    IN p_paymentMethod VARCHAR(20),
    IN p_amount DECIMAL(15,2)
)
BEGIN
    DECLARE v_balance DECIMAL(15,2);
    DECLARE v_totalAmount DECIMAL(15,2);
    DECLARE v_settledAmount DECIMAL(15,2);
    
    START TRANSACTION;
    
    -- Get invoice details
    SELECT 
        (roomCharges + serviceCharges + taxAmount - discountAmount) as total,
        settledAmount
    INTO v_totalAmount, v_settledAmount
    FROM Invoice
    WHERE invoiceID = p_invoiceID;
    
    -- Calculate balance
    SET v_balance = v_totalAmount - v_settledAmount;
    
    -- Validate payment amount
    IF p_amount > v_balance THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Payment amount exceeds balance due';
    END IF;
    
    IF p_amount <= 0 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Payment amount must be positive';
    END IF;
    
    -- Insert payment record
    INSERT INTO Payment (invoiceID, transactionDate, paymentMethod, amount)
    VALUES (p_invoiceID, CURDATE(), p_paymentMethod, p_amount);
    
    COMMIT;
    
    SELECT 'Payment processed successfully' as Message,
        LAST_INSERT_ID() as transactionID,
        (v_totalAmount - v_settledAmount - p_amount) as RemainingBalance;
END//
DELIMITER ;

-- Procedure 4: Add Service to Booking
DELIMITER //
CREATE PROCEDURE sp_AddServiceToBooking(
    IN p_bookingID BIGINT UNSIGNED,
    IN p_serviceID INT UNSIGNED,
    IN p_quantity INT UNSIGNED
)
BEGIN
    DECLARE v_serviceRate DECIMAL(10,2);
    DECLARE v_usageID BIGINT UNSIGNED;
    DECLARE v_bookingStatus VARCHAR(20);
    
    START TRANSACTION;
    
    -- Check booking status
    SELECT bookingStatus INTO v_bookingStatus
    FROM Booking
    WHERE bookingID = p_bookingID;
    
    IF v_bookingStatus NOT IN ('Booked', 'CheckedIn') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Can only add services to active bookings';
    END IF;
    
    -- Validate quantity
    IF p_quantity < 1 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Quantity must be at least 1';
    END IF;

    -- Get service rate
    SELECT ratePerUnit INTO v_serviceRate
    FROM Chargeble_Service
    WHERE serviceID = p_serviceID;
    
    -- Generate unique usage ID
    SET v_usageID = UNIX_TIMESTAMP() * 1000;
    
    -- Insert service usage
    INSERT INTO Service_Usage (usageID, bookingID, serviceID, rate, quantity, usedAt)
    VALUES (v_usageID, p_bookingID, p_serviceID, v_serviceRate, p_quantity, NOW());
    
    COMMIT;
    
    SELECT 'Service added successfully' as Message,
           v_usageID as UsageID,
           (v_serviceRate * p_quantity) as TotalCharge;
END//
DELIMITER ;

-- Procedure 7: Create Booking with Validations (mirrors backend constraints)
DELIMITER //

CREATE PROCEDURE sp_CreateBooking(
    IN p_guestID BIGINT UNSIGNED,
    IN p_branchID BIGINT UNSIGNED,
    IN p_roomID BIGINT UNSIGNED,
    IN p_checkIn DATETIME,
    IN p_checkOut DATETIME,
    IN p_numGuests INT UNSIGNED,
    OUT p_bookingID BIGINT UNSIGNED
)
BEGIN
    -- Declare all variables at the start (required by MySQL)
    DECLARE v_capacity INT;
    DECLARE v_currRate DECIMAL(10,2);
    DECLARE v_roomStatus VARCHAR(20);
    DECLARE v_roomBranch BIGINT UNSIGNED;
    DECLARE v_overlap_count INT;
    DECLARE v_error_msg VARCHAR(255);  -- ✅ moved here

    START TRANSACTION;

    -- Date validations
    IF p_checkOut <= p_checkIn THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-out date must be after check-in date';
    END IF;

    IF p_checkIn < NOW() THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-in date cannot be in the past';
    END IF;

    IF p_checkIn > DATE_ADD(NOW(), INTERVAL 1 YEAR) THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-in date cannot be more than 1 year in advance';
    END IF;

    -- Room validations and capacity/rate fetch
    SELECT r.roomStatus, r.branchID, rt.capacity, rt.currRate
    INTO v_roomStatus, v_roomBranch, v_capacity, v_currRate
    FROM Room r
    JOIN Room_Type rt ON r.typeID = rt.typeID
    WHERE r.roomID = p_roomID
    FOR UPDATE;

    IF v_roomStatus IS NULL THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Room not found';
    END IF;

    IF v_roomBranch <> p_branchID THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Room does not belong to the selected branch';
    END IF;

    IF v_roomStatus <> 'Available' THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Room is not available';
    END IF;

    -- Guest count validations
    IF p_numGuests < 1 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Number of guests must be at least 1';
    END IF;

    IF p_numGuests > v_capacity THEN
        SET v_error_msg = CONCAT('Number of guests (', p_numGuests, ') exceeds room capacity (', v_capacity, ')');
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = v_error_msg;
    END IF;

    -- Prevent overlapping bookings for the same room
    SELECT COUNT(*) INTO v_overlap_count
    FROM Booking
    WHERE roomID = p_roomID
      AND bookingStatus IN ('Booked', 'CheckedIn')
      AND (
            (checkInDate <= p_checkIn AND checkOutDate > p_checkIn)
         OR (checkInDate <  p_checkOut AND checkOutDate >= p_checkOut)
         OR (checkInDate >= p_checkIn AND checkOutDate <= p_checkOut)
      );

    IF v_overlap_count > 0 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Room is already booked for overlapping dates';
    END IF;

    -- Insert booking (rate snapshot at time of booking)
    INSERT INTO Booking (guestID, branchID, roomID, rate, checkInDate, checkOutDate, numGuests, bookingStatus)
    VALUES (p_guestID, p_branchID, p_roomID, v_currRate, p_checkIn, p_checkOut, p_numGuests, 'Booked');

    SET p_bookingID = LAST_INSERT_ID();

    COMMIT;

    SELECT 'Booking created successfully' AS Message, p_bookingID AS bookingID;
END//
DELIMITER ;


-- Procedure 8: Update Booking with Validations
DELIMITER //

CREATE PROCEDURE sp_UpdateBooking(
    IN p_bookingID BIGINT UNSIGNED,
    IN p_checkIn DATETIME,
    IN p_checkOut DATETIME,
    IN p_numGuests INT UNSIGNED
)
BEGIN
    -- Declare all variables at the top
    DECLARE v_roomID BIGINT UNSIGNED;
    DECLARE v_branchID BIGINT UNSIGNED;
    DECLARE v_status VARCHAR(20);
    DECLARE v_capacity INT;
    DECLARE v_overlap_count INT;
    DECLARE v_error_msg VARCHAR(255);  -- ✅ Added for dynamic error messages

    START TRANSACTION;

    -- Fetch current booking
    SELECT roomID, branchID, bookingStatus
    INTO v_roomID, v_branchID, v_status
    FROM Booking
    WHERE bookingID = p_bookingID
    FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Booking not found';
    END IF;

    IF v_status NOT IN ('Booked', 'CheckedIn') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Cannot update cancelled or checked-out booking';
    END IF;

    -- Date validations
    IF p_checkOut <= p_checkIn THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-out date must be after check-in date';
    END IF;

    IF p_checkIn < NOW() THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-in date cannot be in the past';
    END IF;

    IF p_checkIn > DATE_ADD(NOW(), INTERVAL 1 YEAR) THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Check-in date cannot be more than 1 year in advance';
    END IF;

    -- Capacity validation
    SELECT rt.capacity INTO v_capacity
    FROM Room r
    JOIN Room_Type rt ON r.typeID = rt.typeID
    WHERE r.roomID = v_roomID;

    IF p_numGuests < 1 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Number of guests must be at least 1';
    END IF;

    IF p_numGuests > v_capacity THEN
        SET v_error_msg = CONCAT('Number of guests (', p_numGuests, ') exceeds room capacity (', v_capacity, ')');
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = v_error_msg;
    END IF;

    -- Prevent overlap with other bookings for the same room
    SELECT COUNT(*) INTO v_overlap_count
    FROM Booking
    WHERE roomID = v_roomID
      AND bookingID <> p_bookingID
      AND bookingStatus IN ('Booked', 'CheckedIn')
      AND (
            (checkInDate <= p_checkIn AND checkOutDate > p_checkIn)
         OR (checkInDate <  p_checkOut AND checkOutDate >= p_checkOut)
         OR (checkInDate >= p_checkIn AND checkOutDate <= p_checkOut)
      );

    IF v_overlap_count > 0 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Room is already booked for overlapping dates';
    END IF;

    -- Apply update
    UPDATE Booking 
    SET checkInDate = p_checkIn,
        checkOutDate = p_checkOut,
        numGuests = p_numGuests
    WHERE bookingID = p_bookingID;

    COMMIT;

    SELECT 'Booking updated successfully' AS Message;
END//
DELIMITER ;


-- Procedure 9: Create User with format and uniqueness validations
DELIMITER //
CREATE PROCEDURE sp_CreateUser(
    IN p_username VARCHAR(100),
    IN p_userPassword VARCHAR(255),
    IN p_userRole VARCHAR(20),
    IN p_branchID BIGINT UNSIGNED,
    IN p_NIC VARCHAR(20),
    IN p_first_name VARCHAR(20),
    IN p_last_name VARCHAR(20),
    IN p_phone VARCHAR(15),
    IN p_email VARCHAR(30),
    OUT p_userID INT UNSIGNED
)
BEGIN
    DECLARE v_exists INT DEFAULT 0;

    -- Role validation
    IF p_userRole NOT IN ('Admin','Manager','Reception','Staff') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Invalid user role';
    END IF;

    -- NIC validation (old 9 digits + V/X or new 12 digits)
    IF NOT (p_NIC REGEXP '^[0-9]{9}[VvXx]$' OR p_NIC REGEXP '^[0-9]{12}$') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Invalid NIC format';
    END IF;

    -- Email validation (optional)
    IF p_email IS NOT NULL AND p_email <> '' THEN
        IF NOT (p_email REGEXP '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$') THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid email format';
        END IF;
    END IF;

    -- Phone validation (optional, Sri Lankan format +94xxxxxxxxx)
    IF p_phone IS NOT NULL AND p_phone <> '' THEN
        IF NOT (p_phone REGEXP '^\\+94[0-9]{9}$') THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid phone format';
        END IF;
    END IF;

    -- Uniqueness checks
    SELECT COUNT(*) INTO v_exists FROM User_Account WHERE username = p_username;
    IF v_exists > 0 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Username already exists';
    END IF;

    IF p_email IS NOT NULL AND p_email <> '' THEN
        SELECT COUNT(*) INTO v_exists FROM User_Account WHERE email = p_email;
        IF v_exists > 0 THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Email already exists';
        END IF;
    END IF;

    IF p_NIC IS NOT NULL AND p_NIC <> '' THEN
        SELECT COUNT(*) INTO v_exists FROM User_Account WHERE NIC = p_NIC;
        IF v_exists > 0 THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'NIC already exists';
        END IF;
    END IF;

    -- Insert user
    INSERT INTO User_Account (username, userPassword, userRole, branchID, NIC, first_name, last_name, phone, email)
    VALUES (p_username, p_userPassword, p_userRole, p_branchID, p_NIC, p_first_name, p_last_name, p_phone, p_email);

    SET p_userID = LAST_INSERT_ID();

    SELECT 'User created successfully' AS Message, p_userID AS userID;
END//
DELIMITER ;

-- Procedure 10: Update User with validations
DELIMITER //
CREATE PROCEDURE sp_UpdateUser(
    IN p_userID INT UNSIGNED,
    IN p_first_name VARCHAR(20),
    IN p_last_name VARCHAR(20),
    IN p_phone VARCHAR(15),
    IN p_email VARCHAR(30)
)
BEGIN
    DECLARE v_exists INT DEFAULT 0;

    -- Email validation (optional)
    IF p_email IS NOT NULL AND p_email <> '' THEN
        IF NOT (p_email REGEXP '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$') THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid email format';
        END IF;
    END IF;

    -- Phone validation (optional)
    IF p_phone IS NOT NULL AND p_phone <> '' THEN
        IF NOT (p_phone REGEXP '^\\+94[0-9]{9}$') THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid phone format';
        END IF;
    END IF;

    -- Email uniqueness for other users
    IF p_email IS NOT NULL AND p_email <> '' THEN
        SELECT COUNT(*) INTO v_exists FROM User_Account WHERE email = p_email AND userID <> p_userID;
        IF v_exists > 0 THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Email already in use';
        END IF;
    END IF;

    -- Apply update
    UPDATE User_Account
    SET first_name = p_first_name,
        last_name = p_last_name,
        phone = p_phone,
        email = p_email
    WHERE userID = p_userID;

    SELECT 'User updated successfully' AS Message;
END//
DELIMITER ;

-- Procedure 11: Create Guest with format validations
DELIMITER //
CREATE PROCEDURE sp_CreateGuest(
    IN p_firstName VARCHAR(50),
    IN p_lastName VARCHAR(50),
    IN p_phone VARCHAR(20),
    IN p_email VARCHAR(100),
    IN p_idNumber VARCHAR(30),
    OUT p_guestID BIGINT UNSIGNED
)
BEGIN
    DECLARE v_exists INT DEFAULT 0;

    -- Phone validation (Sri Lankan format)
    IF NOT (p_phone REGEXP '^\\+94[0-9]{9}$') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Invalid phone format';
    END IF;

    -- Email validation (optional)
    IF p_email IS NOT NULL AND p_email <> '' THEN
        IF NOT (p_email REGEXP '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$') THEN
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid email format';
        END IF;
    END IF;

    -- idNumber (NIC) validation and uniqueness
    IF NOT (p_idNumber REGEXP '^[0-9]{9}[VvXx]$' OR p_idNumber REGEXP '^[0-9]{12}$') THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Invalid NIC/idNumber format';
    END IF;

    SELECT COUNT(*) INTO v_exists FROM Guest WHERE idNumber = p_idNumber;
    IF v_exists > 0 THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Guest with this idNumber already exists';
    END IF;

    -- Insert guest
    INSERT INTO Guest (firstName, lastName, phone, email, idNumber)
    VALUES (p_firstName, p_lastName, p_phone, p_email, p_idNumber);

    SET p_guestID = LAST_INSERT_ID();

    SELECT 'Guest created successfully' AS Message, p_guestID AS guestID;
END//
DELIMITER ;

-- Procedure 5: Get Room Availability
DELIMITER //
CREATE PROCEDURE sp_GetAvailableRooms(
    IN p_branchID BIGINT UNSIGNED,
    IN p_typeID INT UNSIGNED,
    IN p_checkIn DATETIME,
    IN p_checkOut DATETIME
)
BEGIN
    SELECT r.roomID, r.branchID, r.typeID, r.roomNo, r.roomStatus,
           rt.typeName, rt.capacity, rt.currRate,
           br.branchLocation
    FROM Room r
    JOIN Room_Type rt ON r.typeID = rt.typeID
    JOIN Branch br ON r.branchID = br.branchID
    WHERE r.branchID = p_branchID 
    AND r.typeID = p_typeID 
    AND r.roomStatus = 'Available'
    AND r.roomID NOT IN (
        SELECT roomID 
        FROM Booking 
        WHERE branchID = p_branchID
        AND bookingStatus IN ('Booked', 'CheckedIn')
        AND (
            (checkInDate <= p_checkOut AND checkOutDate > p_checkIn)
            OR (checkInDate < p_checkOut AND checkOutDate >= p_checkIn)
            OR (checkInDate >= p_checkIn AND checkOutDate <= p_checkOut)
        )
    )
    ORDER BY r.roomNo;
END//
DELIMITER ;

-- Procedure 6: Cancel Booking
DELIMITER //
CREATE PROCEDURE sp_CancelBooking(
    IN p_bookingID BIGINT UNSIGNED
)
BEGIN
    DECLARE v_status VARCHAR(20);
    
    START TRANSACTION;
    
    SELECT bookingStatus INTO v_status
    FROM Booking
    WHERE bookingID = p_bookingID;
    
    IF v_status = 'CheckedOut' THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Cannot cancel a checked-out booking';
    END IF;
    
    IF v_status = 'Cancelled' THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Booking is already cancelled';
    END IF;
    
    UPDATE Booking
    SET bookingStatus = 'Cancelled'
    WHERE bookingID = p_bookingID;
    
    COMMIT;
    
    SELECT 'Booking cancelled successfully' as Message;
END//
DELIMITER ;

SELECT 'Stored Procedures created successfully!' as Status;

-- ============================================
-- ADDITIONAL UTILITY/REPORTING PROCEDURES
-- ============================================

-- Login: basic password comparison (expects already-hashed password stored if used)
DELIMITER //
CREATE PROCEDURE sp_Login(
        IN p_username VARCHAR(100),
        IN p_password VARCHAR(255)
)
BEGIN
        DECLARE v_userID INT UNSIGNED;
        DECLARE v_stored VARCHAR(255);
        DECLARE v_role VARCHAR(20);
        DECLARE v_branchID BIGINT UNSIGNED;

        SELECT userID, userPassword, userRole, branchID
        INTO v_userID, v_stored, v_role, v_branchID
        FROM User_Account
        WHERE username = p_username
        LIMIT 1;

        IF v_userID IS NULL OR v_stored <> p_password THEN
                SELECT 0 AS success, NULL AS userID, NULL AS username, NULL AS userRole, NULL AS branchID;
        ELSE
                SELECT 1 AS success, v_userID AS userID, p_username AS username, v_role AS userRole, v_branchID AS branchID;
        END IF;
END//
DELIMITER ;

-- Add payment and atomically update invoice status (triggers also update, this is explicit)
DELIMITER //
CREATE PROCEDURE sp_AddPayment(
        IN p_invoiceID BIGINT UNSIGNED,
        IN p_paymentMethod VARCHAR(20),
        IN p_amount DECIMAL(15,2)
)
BEGIN
        DECLARE v_total DECIMAL(15,2);
        DECLARE v_settled DECIMAL(15,2);

        DECLARE EXIT HANDLER FOR SQLEXCEPTION
        BEGIN
                ROLLBACK;
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment failed — rolled back';
        END;

        START TRANSACTION;

        SELECT (roomCharges + serviceCharges + taxAmount - discountAmount), settledAmount
        INTO v_total, v_settled
        FROM Invoice
        WHERE invoiceID = p_invoiceID
        FOR UPDATE;

        IF v_total IS NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invoice not found';
        END IF;

        IF p_amount <= 0 THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment amount must be positive';
        END IF;

        IF (v_settled + p_amount) > v_total THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment amount exceeds balance due';
        END IF;

        INSERT INTO Payment (invoiceID, transactionDate, paymentMethod, amount)
        VALUES (p_invoiceID, CURDATE(), p_paymentMethod, p_amount);

        UPDATE Invoice
        SET settledAmount = settledAmount + p_amount,
                invoiceStatus = CASE 
                        WHEN (settledAmount + p_amount) >= (roomCharges + serviceCharges + taxAmount - discountAmount) THEN 'Paid'
                        ELSE 'Partially Paid'
                END
        WHERE invoiceID = p_invoiceID;

        COMMIT;

        SELECT LAST_INSERT_ID() AS transactionID;
END//
DELIMITER ;

-- Recalculate invoice totals from Booking + Service_Usage + Tax_Policy
DELIMITER //
CREATE PROCEDURE sp_RecalculateInvoiceTotals(
        IN p_invoiceID BIGINT UNSIGNED
)
BEGIN
        DECLARE v_bookingID BIGINT UNSIGNED;
        DECLARE v_rate DECIMAL(10,2);
        DECLARE v_in DATETIME;
        DECLARE v_out DATETIME;
        DECLARE v_nights INT;
        DECLARE v_roomCharges DECIMAL(15,2);
        DECLARE v_serviceCharges DECIMAL(15,2);
        DECLARE v_taxRate DECIMAL(5,4);
        DECLARE v_taxAmount DECIMAL(15,2);
        DECLARE v_settled DECIMAL(15,2);

        DECLARE EXIT HANDLER FOR SQLEXCEPTION
        BEGIN
                ROLLBACK;
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Recalculation failed — rolled back';
        END;

        START TRANSACTION;

        SELECT i.bookingID, b.rate, b.checkInDate, b.checkOutDate, i.settledAmount
        INTO v_bookingID, v_rate, v_in, v_out, v_settled
        FROM Invoice i
        JOIN Booking b ON b.bookingID = i.bookingID
        WHERE i.invoiceID = p_invoiceID
        FOR UPDATE;

        IF v_bookingID IS NULL THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invoice not found';
        END IF;

        SET v_nights = GREATEST(DATEDIFF(v_out, v_in), 1);
        SET v_roomCharges = v_rate * v_nights;

        SELECT COALESCE(SUM(rate * quantity), 0)
        INTO v_serviceCharges
        FROM Service_Usage
        WHERE bookingID = v_bookingID;

        SELECT rate INTO v_taxRate
        FROM Tax_Policy
        WHERE appliesTo = 'Room'
        LIMIT 1;

        IF v_taxRate IS NULL THEN SET v_taxRate = 0.15; END IF;

        SET v_taxAmount = (v_roomCharges + v_serviceCharges) * v_taxRate;

        UPDATE Invoice
        SET roomCharges = v_roomCharges,
                serviceCharges = v_serviceCharges,
                taxAmount = v_taxAmount,
                invoiceStatus = CASE 
                        WHEN (v_roomCharges + v_serviceCharges + v_taxAmount - discountAmount) <= v_settled THEN 'Paid'
                        WHEN v_settled > 0 THEN 'Partially Paid'
                        ELSE 'Pending'
                END
        WHERE invoiceID = p_invoiceID;

        COMMIT;

        SELECT 'Invoice recalculated' AS Message;
END//
DELIMITER ;

-- Guest billing summary (only unpaid)
DELIMITER //
CREATE PROCEDURE sp_GetGuestBillingSummary()
BEGIN
        SELECT 
                i.invoiceID,
                b.bookingID,
                CONCAT(g.firstName, ' ', g.lastName) AS guestName,
                (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount) AS total_amount,
                i.settledAmount,
                (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount - i.settledAmount) AS unpaid_amount,
                i.invoiceStatus
        FROM Invoice i
        JOIN Booking b ON b.bookingID = i.bookingID
        JOIN Guest g ON g.guestID = b.guestID
        WHERE (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount - i.settledAmount) > 0
        ORDER BY guestName, i.invoiceID;
END//
DELIMITER ;

-- Get guest by ID
DELIMITER //
CREATE PROCEDURE sp_GetGuestById(
        IN p_guestID BIGINT UNSIGNED
)
BEGIN
    SELECT guestID, firstName, lastName, phone, email, idNumber
    FROM Guest
    WHERE guestID = p_guestID;
END//
DELIMITER ;

-- Revenue report by day within a range
DELIMITER //
CREATE PROCEDURE sp_GetRevenueReport(
    IN p_branchID BIGINT UNSIGNED,
    IN p_startDate DATE,
    IN p_endDate DATE
)
BEGIN
    SELECT 
        DATE(b.checkInDate) as date,
        COUNT(b.bookingID) as bookings,
        SUM(i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount) as total_revenue,
        SUM(i.settledAmount) as collected_amount
    FROM Booking b
    INNER JOIN Invoice i ON b.bookingID = i.bookingID
    WHERE (p_branchID IS NULL OR b.branchID = p_branchID)
        AND DATE(b.checkInDate) BETWEEN p_startDate AND p_endDate
    GROUP BY DATE(b.checkInDate)
    ORDER BY DATE(b.checkInDate);
END//
DELIMITER ;

-- Room occupancy/availability snapshot across a date window
DELIMITER //
CREATE PROCEDURE sp_GetRoomOccupancyReport(
    IN p_startDate DATE,
    IN p_endDate DATE
)
BEGIN
    SELECT 
        br.branchLocation,
        r.roomNo,
        CASE 
            WHEN EXISTS (
                SELECT 1 FROM Booking bk
                WHERE bk.roomID = r.roomID
                    AND bk.checkInDate < DATE_ADD(p_endDate, INTERVAL 1 DAY)
                    AND bk.checkOutDate > p_startDate
                    AND bk.bookingStatus IN ('Booked','CheckedIn')
            )
            THEN 'Unavailable'
            ELSE 'Available'
        END AS availability
    FROM Room r
    INNER JOIN Branch br ON r.branchID = br.branchID
    ORDER BY br.branchLocation, r.roomNo;
END//
DELIMITER ;

-- Aggregated services per room
DELIMITER //
CREATE PROCEDURE sp_GetServiceUsagePerRoom()
BEGIN
    SELECT
        br.branchLocation,
        r.roomNo,
        cs.serviceType,
        SUM(su.quantity) AS total_quantity,
        SUM(su.rate * su.quantity) AS total_amount
    FROM Service_Usage su
    INNER JOIN Booking bk ON su.bookingID = bk.bookingID
    INNER JOIN Room r ON bk.roomID = r.roomID
    INNER JOIN Branch br ON r.branchID = br.branchID
    INNER JOIN Chargeble_Service cs ON su.serviceID = cs.serviceID
    GROUP BY br.branchLocation, r.roomNo, cs.serviceType
    ORDER BY br.branchLocation, r.roomNo, cs.serviceType;
END//
DELIMITER ;

-- Change room for an active booking (Booked/CheckedIn) with overlap/capacity checks
DELIMITER //
CREATE PROCEDURE sp_ChangeRoom(
    IN p_bookingID BIGINT UNSIGNED,
    IN p_newRoomID BIGINT UNSIGNED
)
BEGIN
    DECLARE v_oldRoomID BIGINT UNSIGNED;
    DECLARE v_status VARCHAR(20);
    DECLARE v_branchID BIGINT UNSIGNED;
    DECLARE v_checkIn DATETIME;
    DECLARE v_checkOut DATETIME;
    DECLARE v_capacity INT;
    DECLARE v_numGuests INT;
    DECLARE v_overlap INT;
    DECLARE v_newBranch BIGINT UNSIGNED;
    DECLARE v_newStatus VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Room change failed — rolled back';
    END;

    START TRANSACTION;

    SELECT roomID, bookingStatus, branchID, checkInDate, checkOutDate, numGuests
    INTO v_oldRoomID, v_status, v_branchID, v_checkIn, v_checkOut, v_numGuests
    FROM Booking
    WHERE bookingID = p_bookingID
    FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Booking not found';
    END IF;

    IF v_status NOT IN ('Booked','CheckedIn') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only active bookings can be moved';
    END IF;

    SELECT r.branchID, r.roomStatus, rt.capacity
    INTO v_newBranch, v_newStatus, v_capacity
    FROM Room r
    JOIN Room_Type rt ON r.typeID = rt.typeID
    WHERE r.roomID = p_newRoomID
    FOR UPDATE;

    IF v_newBranch IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'New room not found';
    END IF;

    IF v_newBranch <> v_branchID THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'New room must be in the same branch';
    END IF;

    IF v_newStatus <> 'Available' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'New room is not available';
    END IF;

    IF v_numGuests > v_capacity THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Guest count exceeds new room capacity';
    END IF;

    SELECT COUNT(*) INTO v_overlap
    FROM Booking
    WHERE roomID = p_newRoomID
        AND bookingID <> p_bookingID
        AND bookingStatus IN ('Booked','CheckedIn')
        AND (
                    (checkInDate <= v_checkIn AND checkOutDate > v_checkIn)
             OR (checkInDate <  v_checkOut AND checkOutDate >= v_checkOut)
             OR (checkInDate >= v_checkIn AND checkOutDate <= v_checkOut)
        );

    IF v_overlap > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'New room is already booked for overlapping dates';
    END IF;

    -- Apply change
    UPDATE Booking
    SET roomID = p_newRoomID
    WHERE bookingID = p_bookingID;

    COMMIT;

    SELECT 'Room changed successfully' AS Message;
END//
DELIMITER ;

-- Outstanding invoices (optional branch filter)
DELIMITER //
CREATE PROCEDURE sp_GetOutstandingInvoices(
    IN p_branchID BIGINT UNSIGNED
)
BEGIN
    SELECT 
        i.invoiceID,
        i.bookingID,
        (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount) AS totalAmount,
        i.settledAmount,
        (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount - i.settledAmount) AS balanceDue,
        i.invoiceStatus,
        g.firstName, g.lastName, g.phone,
        b.checkOutDate,
        br.branchLocation
    FROM Invoice i
    JOIN Booking b ON i.bookingID = b.bookingID
    JOIN Guest g ON b.guestID = g.guestID
    JOIN Branch br ON b.branchID = br.branchID
    WHERE (i.roomCharges + i.serviceCharges + i.taxAmount - i.discountAmount - i.settledAmount) > 0
        AND (p_branchID IS NULL OR b.branchID = p_branchID)
    ORDER BY b.checkOutDate;
END//
DELIMITER ;
